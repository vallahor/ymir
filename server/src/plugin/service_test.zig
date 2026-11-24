//! The error table of service tools (host services v1), run for a Lua plugin and for a native
//! plugin through the tool call of the plugin host: the callbacks, the credential, the checked
//! envelope and the transport. Each case gives one exact tool-result text and error flag.
//!
//! The table follows the host services v1 contract (sdk/plugin/SERVICES.md of the plugin SDK,
//! "Failures"): every failure text is fixed and holds no secret; a failed callback is a Lua
//! error, a native error emit or a native non-zero return; an `is_error` member of a result is
//! data; every batch entry is checked before any I/O; a transport, cancel or limit failure
//! stops the operation with no partial result, and nothing is sent again.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const c = @import("ymir_plugin_h");
const Host = @import("host.zig");
const Package = @import("package.zig");
const NativePlugin = @import("native_plugin.zig");
const Plugin = @import("invoke.zig");
const service = @import("service.zig");

const testing = std.testing;
const Failure = service.Failure;
const Runtime = enum { lua, native };

const KEY_ENV = "YMIR_SERVICE_TABLE_KEY";
const SECRET = "secret-token";
const BASE = "https://jira.example";
const TOOL = "plugin__demo__svc";

const MANIFEST = "{\"id\":\"demo\",\"version\":\"1\",\"contract\":1,\"experimental\":true," ++
    "\"runtime\":\"lua\",\"entry\":\"plugin.lua\",\"roles\":\"server\"}";

/// `tool.svc` returns its arguments as the envelope, or fails on a case name;
/// `tool.svc.response` returns its input, or acts on a response path.
const LUA_ENTRY =
    \\return function(operation, input)
    \\  if operation == "register" then
    \\    return ymir.json.encode(ymir.json.array({
    \\      {kind = "tool", id = "svc", description = "Service", input_schema = "{}",
    \\       service_version = 1, base = "https://jira.example",
    \\       key_env = "YMIR_SERVICE_TABLE_KEY"}}))
    \\  end
    \\  if operation == "tool.svc" then
    \\    if input == '"request_error"' or input == '"request_status"' then
    \\      error("request callback failed")
    \\    end
    \\    if input == '"request_text"' then return "not json" end
    \\    return input
    \\  end
    \\  if operation == "tool.svc.response" then
    \\    if string.find(input, "/response_error") then error("response callback failed") end
    \\    if string.find(input, "/response_text") then return "not json" end
    \\    if string.find(input, "/response_is_error") then
    \\      return '{"is_error":true,"text":"remote refused"}'
    \\    end
    \\    if string.find(input, "/response_huge") then
    \\      return '"' .. string.rep("x", 1048576) .. '"'
    \\    end
    \\    return input
    \\  end
    \\  error("no operation " .. operation)
    \\end
;

/// The native twin of `LUA_ENTRY`: a request failure is an error emit or a non-zero return.
const NativeEntry = struct {
    const String = NativePlugin.String;
    var huge: [Plugin.PAYLOAD_BYTES_MAX + 1]u8 = undefined;

    const api: NativePlugin.Api = .{
        .struct_size = @sizeOf(NativePlugin.Api),
        .abi_major = NativePlugin.ABI_MAJOR,
        .abi_minor = NativePlugin.ABI_MINOR,
        .contract_major = NativePlugin.CONTRACT_MAJOR,
        .create = create,
        .invoke = invoke,
        .destroy = destroy,
    };

    fn entry(_: u32, _: u32) callconv(.c) ?*const NativePlugin.Api {
        return &api;
    }

    fn create(_: String, context: ?*?*anyopaque) callconv(.c) i32 {
        context.?.* = null;
        return 0;
    }

    fn destroy(_: ?*anyopaque) callconv(.c) void {}

    fn view(text: []const u8) String {
        return .{ .data = text.ptr, .len = text.len };
    }

    fn bytes(string: String) []const u8 {
        return if (string.len == 0) "" else string.data[0..@intCast(string.len)];
    }

    fn invoke(
        _: ?*anyopaque,
        operation: String,
        input: String,
        _: String,
        emit: c.ymir_plugin_emit,
        receiver: ?*anyopaque,
    ) callconv(.c) i32 {
        const send = emit.?;
        const op = bytes(operation);
        const in = bytes(input);
        if (std.mem.eql(u8, op, "tool.svc")) {
            if (std.mem.eql(u8, in, "\"request_error\"")) {
                send(receiver, 1, view("request callback failed"));
                return 0;
            }
            if (std.mem.eql(u8, in, "\"request_status\"")) {
                send(receiver, 0, view("{}"));
                return 7;
            }
            if (std.mem.eql(u8, in, "\"request_text\"")) {
                send(receiver, 0, view("not json"));
                return 0;
            }
            send(receiver, 0, input);
            return 0;
        }
        if (std.mem.eql(u8, op, "tool.svc.response")) {
            if (std.mem.find(u8, in, "/response_error") != null) {
                send(receiver, 1, view("response callback failed"));
            } else if (std.mem.find(u8, in, "/response_text") != null) {
                send(receiver, 0, view("not json"));
            } else if (std.mem.find(u8, in, "/response_is_error") != null) {
                send(receiver, 0, view("{\"is_error\":true,\"text\":\"remote refused\"}"));
            } else if (std.mem.find(u8, in, "/response_huge") != null) {
                send(receiver, 0, view(&huge));
            } else {
                send(receiver, 0, input);
            }
            return 0;
        }
        send(receiver, 1, view("no operation"));
        return 1;
    }
};

const Credential = enum { set, unset, empty, spaced };

fn credential_get(context: *const anyopaque, name: []const u8) ?[]const u8 {
    const credential: *const Credential = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, name, KEY_ENV)) return null;
    return switch (credential.*) {
        .set => SECRET,
        .unset => null,
        .empty => "",
        .spaced => "secret token",
    };
}

/// The fake origin's paths: each answers as its name says.
const Route = enum {
    ok,
    s404,
    setup,
    fail,
    timeout,
    limit,
    big,
    quotes,
    cancel,
    response_error,
    response_text,
    response_is_error,
    response_huge,
};

/// A body of 600 KiB: two of them pass 1 MiB.
const BIG_BYTES = 600 * 1024;

/// A host with the `svc` service tool of one runtime, its fake origin and its credential.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    host: Host,
    stop: std.atomic.Value(bool) = .init(false),
    credential: Credential = .set,
    sends: u32 = 0,
    /// Every send carried the bearer credential.
    authorized: bool = true,

    /// The fixture must not move after `init`: the host keeps pointers into it.
    fn init(fixture: *Fixture, runtime: Runtime) !void {
        fixture.* = .{
            .tmp = testing.tmpDir(.{}),
            .arena_state = .init(testing.allocator),
            .host = undefined,
        };
        errdefer fixture.tmp.cleanup();
        errdefer fixture.arena_state.deinit();
        const arena = fixture.arena_state.allocator();
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const length = try fixture.tmp.dir.realPath(testing.io, &real);
        const base = try arena.dupe(u8, real[0..length]);
        try fixture.tmp.dir.createDirPath(testing.io, "state");
        fixture.host = try .init(testing.allocator, testing.io, .{
            .plugins_dir = try std.fs.path.join(arena, &.{ base, "state", "plugins" }),
            .store_path = try std.fs.path.join(arena, &.{ base, "state", "plugins.db" }),
            .root = base,
            .services = .{
                .transport = .{ .context = fixture, .send_fn = send, .exchange_fn = exchange },
                .credentials = .{ .context = &fixture.credential, .get_fn = credential_get },
            },
        });
        errdefer fixture.host.deinit();
        switch (runtime) {
            .lua => try fixture.load_lua(arena, base),
            .native => try fixture.load_native(arena),
        }
    }

    fn deinit(fixture: *Fixture) void {
        fixture.host.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn load_lua(fixture: *Fixture, arena: Allocator, base: []const u8) !void {
        const io = testing.io;
        const dir = fixture.tmp.dir;
        try dir.createDirPath(io, "source");
        try dir.writeFile(io, .{ .sub_path = "source/plugin.json", .data = MANIFEST });
        try dir.writeFile(io, .{ .sub_path = "source/plugin.lua", .data = LUA_ENTRY });
        const host = &fixture.host;
        try host.install(arena, try std.fs.path.join(arena, &.{ base, "source" }), null);
        try host.set(arena, "demo", .trust, null);
        try host.set(arena, "demo", .enable, null);
        try host.reload(arena, null);
    }

    fn load_native(fixture: *Fixture, arena: Allocator) !void {
        const host = &fixture.host;
        {
            const packages = try host.gpa.alloc(Package, 1);
            errdefer host.gpa.free(packages);
            var native: NativePlugin = undefined;
            try native.start(host.gpa, NativeEntry.entry, "{}", null);
            packages[0] = .{
                .arena = .init(host.gpa),
                .manifest = .{
                    .id = "demo",
                    .version = "1",
                    .runtime = .native,
                    .entry = "unused",
                    .roles = .server,
                },
                .runtime = .{ .native = native },
            };
            host.active = packages;
        }
        try host.registry.publish(arena, &.{.{
            .plugin = "demo",
            .descriptors = &.{.{ .tool = .{
                .id = "svc",
                .description = "Service",
                .input_schema = "{}",
                .service = .{ .base = BASE, .key_env = KEY_ENV },
            } }},
        }}, null);
    }

    fn exchange(
        _: *anyopaque,
        _: Allocator,
        _: service.WebSocket,
    ) service.Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }

    fn send(
        context: *anyopaque,
        arena: Allocator,
        request: service.Send,
    ) service.Transport.Error!service.Response {
        const fixture: *Fixture = @ptrCast(@alignCast(context));
        fixture.sends += 1;
        fixture.authorized = fixture.authorized and
            std.mem.eql(u8, request.authorization, "Bearer " ++ SECRET);
        const path = request.url[request.origin.len..];
        const route = std.meta.stringToEnum(Route, path[1..]) orelse return error.Transport;
        return switch (route) {
            .ok, .response_error, .response_text, .response_is_error, .response_huge => .{
                .status = 200,
                .body = path,
            },
            .s404 => .{ .status = 404, .body = path },
            .setup => error.Setup,
            .fail => error.Transport,
            .timeout => error.Timeout,
            .limit => error.Limit,
            .big, .quotes => body: {
                const body = try arena.alloc(u8, BIG_BYTES);
                @memset(body, if (route == .big) 'a' else '"');
                break :body .{ .status = 200, .body = body };
            },
            .cancel => cancel: {
                fixture.stop.store(true, .release);
                break :cancel .{ .status = 200, .body = path };
            },
        };
    }
};

const Case = struct {
    name: []const u8,
    /// The final arguments: the envelope `tool.svc` returns, or a request case name.
    args: []const u8,
    credential: Credential = .set,
    /// The stop is set before the call.
    stopped: bool = false,
    text: []const u8,
    is_error: bool = true,
    /// The requests the origin got.
    sends: u32 = 0,
};

fn get(comptime path: []const u8) []const u8 {
    return "{\"method\":\"GET\",\"path\":\"" ++ path ++ "\"}";
}

fn http(comptime requests: []const u8) []const u8 {
    return "{\"kind\":\"http\",\"requests\":[" ++ requests ++ "]}";
}

fn header(comptime name: []const u8, comptime value: []const u8) []const u8 {
    return "{\"name\":\"" ++ name ++ "\",\"value\":\"" ++ value ++ "\"}";
}

/// One GET of `/ok` with `headers`, comma separated.
fn get_with(comptime headers: []const u8) []const u8 {
    return http("{\"method\":\"GET\",\"path\":\"/ok\",\"headers\":[" ++ headers ++ "]}");
}

fn many_headers(comptime count: u32) []const u8 {
    @setEvalBranchQuota(100_000);
    comptime var text: []const u8 = header("X-0", "v");
    inline for (1..count) |index| text = text ++ "," ++ header(fmt_name(index), "v");
    return text;
}

fn fmt_name(comptime index: usize) []const u8 {
    return std.fmt.comptimePrint("X-{d}", .{index});
}

const LONG_VALUE: []const u8 = &@as([service.HEADER_BYTES_MAX]u8, @splat('v'));

fn gets(comptime count: u32) []const u8 {
    comptime var text: []const u8 = get("/ok");
    inline for (1..count) |_| text = text ++ "," ++ get("/ok");
    return text;
}

const LONG_PATH = path: {
    var path: [service.PATH_BYTES_MAX + 1]u8 = @splat('a');
    path[0] = '/';
    const final = path;
    break :path &final;
};

const REQUEST_TRANSFORM = Failure.request_transform.text();
const NO_CREDENTIAL = Failure.no_credential.text();
const INVALID_REQUEST = Failure.invalid_request.text();
const RESPONSE_LIMIT = Failure.response_limit.text();
const RESPONSE_TRANSFORM = Failure.response_transform.text();

const CASES = [_]Case{
    // The request callback.
    .{
        .name = "a request callback error (Lua error, native error emit)",
        .args = "\"request_error\"",
        .text = REQUEST_TRANSFORM,
    },
    .{
        .name = "a request callback failure (Lua error, native non-zero return)",
        .args = "\"request_status\"",
        .text = REQUEST_TRANSFORM,
    },
    .{
        .name = "a request callback output that is not JSON",
        .args = "\"request_text\"",
        .text = REQUEST_TRANSFORM,
    },
    .{ .name = "arguments that are not JSON", .args = "{", .text = REQUEST_TRANSFORM },
    // The credential, before the envelope check.
    .{
        .name = "a credential that is not set",
        .args = http(get("/ok")),
        .credential = .unset,
        .text = NO_CREDENTIAL,
    },
    .{
        .name = "an empty credential",
        .args = http(get("/ok")),
        .credential = .empty,
        .text = NO_CREDENTIAL,
    },
    .{
        .name = "no credential and an invalid envelope",
        .args = http(get("//evil.example/x")),
        .credential = .unset,
        .text = NO_CREDENTIAL,
    },
    .{
        .name = "a credential with a space",
        .args = http(get("/ok")),
        .credential = .spaced,
        .text = Failure.invalid_credential.text(),
    },
    // The envelope, checked whole before any send.
    .{ .name = "an envelope that is not an object", .args = "[]", .text = INVALID_REQUEST },
    .{
        .name = "an unknown envelope field",
        .args = "{\"kind\":\"http\",\"requests\":[" ++ get("/ok") ++ "],\"retry\":true}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an unknown kind",
        .args = "{\"kind\":\"ftp\",\"requests\":[" ++ get("/ok") ++ "]}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an http envelope with a path",
        .args = "{\"kind\":\"http\",\"path\":\"/x\",\"requests\":[" ++ get("/ok") ++ "]}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an http envelope with a receive count",
        .args = "{\"kind\":\"http\",\"receive\":1,\"requests\":[" ++ get("/ok") ++ "]}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a timeout over 60000 ms",
        .args = "{\"kind\":\"http\",\"timeout_ms\":60001,\"requests\":[" ++ get("/ok") ++ "]}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a negative timeout",
        .args = "{\"kind\":\"http\",\"timeout_ms\":-1,\"requests\":[" ++ get("/ok") ++ "]}",
        .text = INVALID_REQUEST,
    },
    .{ .name = "no requests", .args = http(""), .text = INVALID_REQUEST },
    .{ .name = "17 requests", .args = http(gets(17)), .text = INVALID_REQUEST },
    .{
        .name = "a method that is not GET, POST, PUT, PATCH or DELETE",
        .args = http("{\"method\":\"TRACE\",\"path\":\"/ok\"}"),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a lower-case method",
        .args = http("{\"method\":\"get\",\"path\":\"/ok\"}"),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an unknown request field",
        .args = http("{\"method\":\"GET\",\"path\":\"/ok\",\"url\":\"/x\"}"),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a body that is not text",
        .args = http("{\"method\":\"POST\",\"path\":\"/ok\",\"body\":{}}"),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a path with an authority",
        .args = http(get("//evil.example/x")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an absolute URL",
        .args = http(get("https://evil.example/x")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an encoded slash in the path",
        .args = http(get("/a%2Fb")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an encoded backslash in the path",
        .args = http(get("/a%5cb")),
        .text = INVALID_REQUEST,
    },
    .{ .name = "a backslash in the path", .args = http(get("/a\\\\b")), .text = INVALID_REQUEST },
    .{
        .name = "an encoded CR in the query",
        .args = http(get("/a?x=%0d")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an encoded NUL in the query",
        .args = http(get("/a?x=%00")),
        .text = INVALID_REQUEST,
    },
    .{ .name = "a fragment", .args = http(get("/a#b")), .text = INVALID_REQUEST },
    .{ .name = "a path over 8192 bytes", .args = http(get(LONG_PATH)), .text = INVALID_REQUEST },
    .{
        .name = "an Authorization header",
        .args = get_with(header("Authorization", "Bearer x")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a Proxy- header",
        .args = get_with(header("Proxy-Authorization", "x")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a Sec-WebSocket- header",
        .args = get_with(header("Sec-WebSocket-Key", "x")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a header name used twice in other cases",
        .args = get_with(header("X-A", "1") ++ "," ++ header("x-a", "2")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a TE header",
        .args = get_with(header("TE", "trailers")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "33 headers",
        .args = get_with(many_headers(33)),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "headers over 8192 bytes",
        .args = get_with(header("X-A", LONG_VALUE)),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a header value with a tab",
        .args = get_with(header("X-A", "a\\tb")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a header name with a space",
        .args = get_with(header("X A", "1")),
        .text = INVALID_REQUEST,
    },
    .{
        .name = "an invalid second entry stops the first",
        .args = http(get("/ok") ++ "," ++ get("//evil.example/x")),
        .text = INVALID_REQUEST,
    },
    // The transport: a failure stops the operation, nothing is sent again.
    .{
        .name = "a transport failure on request 2 of 3",
        .args = http(get("/ok") ++ "," ++ get("/fail") ++ "," ++ get("/ok")),
        .text = Failure.transport.text(),
        .sends = 2,
    },
    .{
        .name = "a transport setup failure on request 2 of 3",
        .args = http(get("/ok") ++ "," ++ get("/setup") ++ "," ++ get("/ok")),
        .text = "plugin service: service transport setup failed",
        .sends = 2,
    },
    .{
        .name = "a timeout",
        .args = http(get("/timeout") ++ "," ++ get("/ok")),
        .text = Failure.timeout.text(),
        .sends = 1,
    },
    .{
        .name = "a response body over 1 MiB",
        .args = http(get("/limit") ++ "," ++ get("/ok")),
        .text = RESPONSE_LIMIT,
        .sends = 1,
    },
    .{
        .name = "response bodies over 1 MiB together",
        .args = http(get("/big") ++ "," ++ get("/big") ++ "," ++ get("/ok")),
        .text = RESPONSE_LIMIT,
        .sends = 2,
    },
    .{
        .name = "a response result over 1 MiB with its escapes",
        .args = http(get("/quotes")),
        .text = RESPONSE_LIMIT,
        .sends = 1,
    },
    .{
        .name = "a cancel during request 1 of 2",
        .args = http(get("/cancel") ++ "," ++ get("/ok")),
        .text = Failure.cancelled.text(),
        .sends = 1,
    },
    .{
        .name = "a cancel before the dispatch",
        .args = http(get("/ok")),
        .stopped = true,
        .text = "plugin tool cancelled before dispatch",
    },
    // The responses and the response callback.
    .{
        .name = "a non-2xx status is a response",
        .args = http(get("/s404") ++ "," ++ get("/ok")),
        .text = "{\"responses\":[{\"status\":404,\"body\":\"/s404\"}," ++
            "{\"status\":200,\"body\":\"/ok\"}]}",
        .is_error = false,
        .sends = 2,
    },
    .{
        .name = "a response callback error",
        .args = http(get("/response_error")),
        .text = RESPONSE_TRANSFORM,
        .sends = 1,
    },
    .{
        .name = "a response callback output that is not JSON",
        .args = http(get("/response_text")),
        .text = RESPONSE_TRANSFORM,
        .sends = 1,
    },
    .{
        .name = "a response callback output over 1 MiB",
        .args = http(get("/response_huge")),
        .text = RESPONSE_TRANSFORM,
        .sends = 1,
    },
    .{
        .name = "an is_error member is data",
        .args = http(get("/response_is_error")),
        .text = "{\"is_error\":true,\"text\":\"remote refused\"}",
        .is_error = false,
        .sends = 1,
    },
    .{
        .name = "a WebSocket envelope with requests",
        .args = "{\"kind\":\"websocket\",\"path\":\"/events\",\"requests\":[" ++ get("/ok") ++ "]}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a WebSocket envelope with an authority path",
        .args = "{\"kind\":\"websocket\",\"path\":\"//evil.example/events\"}",
        .text = INVALID_REQUEST,
    },
    .{
        .name = "a WebSocket envelope with a receive count over 32",
        .args = "{\"kind\":\"websocket\",\"path\":\"/events\",\"receive\":33}",
        .text = INVALID_REQUEST,
    },
    // Kept difference: this server has no WebSocket client, so a valid WebSocket envelope
    // fails before any I/O.
    .{
        .name = "a WebSocket envelope",
        .args = "{\"kind\":\"websocket\",\"path\":\"/events\",\"messages\":[\"m\"],\"receive\":1}",
        .text = Failure.websocket_unavailable.text(),
    },
};

fn run_table(runtime: Runtime) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(runtime);
    defer fixture.deinit();
    var call_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer call_arena.deinit();
    var mismatches: u32 = 0;
    for (CASES) |case| {
        _ = call_arena.reset(.retain_capacity);
        fixture.sends = 0;
        fixture.authorized = true;
        fixture.credential = case.credential;
        fixture.stop.store(case.stopped, .release);
        const outcome = try fixture.host.call_tool(call_arena.allocator(), TOOL, case.args, .{
            .stop = &fixture.stop,
        });
        const secret_free = std.mem.find(u8, outcome.text, SECRET) == null and
            std.mem.find(u8, outcome.text, KEY_ENV) == null;
        const matched = outcome.is_error == case.is_error and fixture.sends == case.sends and
            std.mem.eql(u8, outcome.text, case.text) and fixture.authorized and secret_free;
        if (!matched) {
            mismatches += 1;
            std.debug.print("{t}: {s}: is_error {} sends {d} authorized {} text {s}\n", .{
                runtime,
                case.name,
                outcome.is_error,
                fixture.sends,
                fixture.authorized,
                outcome.text[0..@min(outcome.text.len, 160)],
            });
        }
    }
    try testing.expectEqual(0, mismatches);
}

test "plugin service table: a Lua plugin gives the fixed text of each case" {
    try run_table(.lua);
}

test "plugin service table: a native plugin gives the fixed text of each case" {
    try run_table(.native);
}
