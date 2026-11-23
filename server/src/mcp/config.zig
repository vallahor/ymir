//! MCP server configuration and consent. Servers are rows of `mcp_config` in `<state>/mcp.db`
//! per project root; a server starts only when its row is trusted and enabled. The stored
//! config names environment variables for `env` and `headers`, never secrets: the values are
//! read from the server's own environment at start. A missing, empty or invalid value fails the
//! start with a text that does not hold the value. A stdio server gets only its named variables:
//! no PATH, HOME or provider key is passed on. Only the `Authorization` and `X-API-Key` headers
//! are allowed. No model tool writes these rows.
//!
//! The database is the user's own: `store/private.zig` checks the file and its folder before
//! SQLite opens it.

const std = @import("std");
const builtin = @import("builtin");
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const protocol = @import("protocol.zig");
const private = @import("../store/private.zig");

const IS_WINDOWS = builtin.os.tag == .windows;

pub const Error = protocol.Error;

/// The most servers that start for one project root.
pub const CONFIGS_MAX: u32 = 16;
pub const CONFIG_BYTES_MAX: u32 = 64 * 1024;
/// The most args, env entries and headers of one server together.
pub const CONFIG_ITEMS_MAX: u32 = 256;
pub const ID_BYTES_MAX: u32 = 128;
pub const Transport = enum { stdio, http };

/// The URL schemes of an HTTP server.
const Scheme = enum { http, https };

/// The headers a stored config may set; names compare without case.
pub const HeaderName = enum {
    authorization,
    x_api_key,

    const MAP = std.StaticStringMapWithEql(
        HeaderName,
        std.static_string_map.eqlAsciiIgnoreCase,
    ).initComptime(.{
        .{ "authorization", .authorization },
        .{ "x-api-key", .x_api_key },
    });
    const TEXT = std.EnumArray(
        HeaderName,
        []const u8,
    ).init(.{ .authorization = "Authorization", .x_api_key = "X-API-Key" });

    pub fn parse(name_text: []const u8) ?HeaderName {
        return MAP.get(name_text);
    }

    pub fn text(name: HeaderName) []const u8 {
        return TEXT.get(name);
    }
};

/// The consent store's file name in the state folder.
pub const STORE_FILE = "mcp.db";

/// The stored form (`mcp_config.config`).
pub const Stored = struct {
    transport: Transport,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    /// Variable name in the child -> variable name in the server's environment.
    env: std.json.ArrayHashMap([]const u8) = .{},
    url: []const u8 = "",
    /// Header name -> variable name in the server's environment.
    headers: std.json.ArrayHashMap([]const u8) = .{},
};

pub const Header = struct { name: []const u8, value: []const u8 };

/// A server ready to start: every value resolved.
pub const Server = struct {
    id: []const u8,
    transport: Transport,
    /// stdio: the command, then its args.
    argv: []const []const u8 = &.{},
    /// stdio: "NAME=value" entries; the child gets exactly these.
    env: []const []const u8 = &.{},
    /// http: the endpoint.
    url: []const u8 = "",
    headers: []const Header = &.{},
};

/// Parses and resolves one stored config. `environ` holds "NAME=value" entries.
pub fn parse(
    arena: std.mem.Allocator,
    id: []const u8,
    text: []const u8,
    environ: []const []const u8,
) Error!Server {
    if (id.len == 0 or id.len > ID_BYTES_MAX) return error.Config;
    if (text.len > CONFIG_BYTES_MAX) return error.Limit;
    // A config stored by a newer or older build still reads: an unknown member is ignored.
    const stored = std.json.parseFromSliceLeaky(
        Stored,
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Config,
    };
    const items = stored.args.len + stored.env.map.count() + stored.headers.map.count();
    if (items > CONFIG_ITEMS_MAX) return error.Limit;
    switch (stored.transport) {
        .stdio => {
            if (stored.command.len == 0 or stored.url.len > 0 or stored.headers.map.count() > 0)
                return error.Config;
            const argv = try arena.alloc([]const u8, 1 + stored.args.len);
            argv[0] = stored.command;
            @memcpy(argv[1..], stored.args);
            var env: std.ArrayList([]const u8) = .empty;
            var it = stored.env.map.iterator();
            while (it.next()) |entry| {
                if (!variable_name(entry.key_ptr.*) or !variable_name(entry.value_ptr.*))
                    return error.Config;
                const value = try lookup(environ, entry.value_ptr.*);
                try env.append(arena, try arena.print("{s}={s}", .{ entry.key_ptr.*, value }));
            }
            return .{ .id = id, .transport = .stdio, .argv = argv, .env = env.items };
        },
        .http => {
            if (stored.command.len > 0 or stored.args.len > 0 or stored.env.map.count() > 0)
                return error.Config;
            const uri = std.Uri.parse(stored.url) catch return error.Config;
            _ = std.meta.stringToEnum(Scheme, uri.scheme) orelse return error.Config;
            if (uri.host == null) return error.Config;
            const headers = try arena.alloc(Header, stored.headers.map.count());
            var it = stored.headers.map.iterator();
            var index: usize = 0;
            while (it.next()) |entry| : (index += 1) {
                const name = HeaderName.parse(entry.key_ptr.*) orelse return error.Config;
                if (!variable_name(entry.value_ptr.*)) return error.Config;
                const value = try lookup(environ, entry.value_ptr.*);
                headers[index] = .{ .name = name.text(), .value = value };
            }
            return .{ .id = id, .transport = .http, .url = stored.url, .headers = headers };
        },
    }
}

/// The value of variable `name` in `environ`. Missing, empty, or with a line break, a zero
/// byte or another control byte: `Variable`, and the value goes nowhere.
fn lookup(environ: []const []const u8, name: []const u8) Error![]const u8 {
    const value = for (environ) |entry| {
        if (entry.len > name.len and entry[name.len] == '=' and std.mem.startsWith(u8, entry, name))
            break entry[name.len + 1 ..];
    } else return error.Variable;
    if (value.len == 0) return error.Variable;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.Variable;
    return value;
}

fn variable_name(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    return true;
}

pub const Row = struct { id: []const u8, config: []const u8 };

/// The trusted and enabled servers of `root`, by id, at most `CONFIGS_MAX`.
pub fn load_enabled(
    arena: std.mem.Allocator,
    db: sqlite.Db,
    root: []const u8,
) (sqlite.Error || error{OutOfMemory})![]Row {
    var statement = try db.prepare("SELECT id, config FROM mcp_config WHERE root = ?1 AND " ++
        "trusted = 1 AND enabled = 1 ORDER BY id LIMIT 16");
    defer statement.finalize();
    try statement.bind_text(1, root);
    var rows: std.ArrayList(Row) = .empty;
    while (rows.items.len < CONFIGS_MAX and try statement.step()) {
        try rows.append(arena, .{
            .id = try arena.dupe(u8, statement.column_text(0)),
            .config = try arena.dupe(u8, statement.column_text(1)),
        });
    }
    return rows.items;
}

comptime {
    std.debug.assert(CONFIGS_MAX == 16);
}

pub const OpenError = private.OpenError;

/// Opens `<state>/mcp.db` after the owner checks; a missing file is made private first.
pub fn open_store(path: [:0]const u8, refusal: *store.Refusal) OpenError!sqlite.Db {
    return private.open_consent(.mcp, path, refusal);
}

const testing = std.testing;

const ENVIRON = [_][]const u8{
    "PATH=/usr/bin:/bin",
    "TOKEN_VAR=s3cret",
    "HOME=/home/u",
    "EMPTY_VAR=",
    "BAD_VAR=a\nb",
    "ANTHROPIC_API_KEY=k",
};

test "mcp config: stored configs resolve at the boundary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stdio = try parse(arena, "files", "{\"transport\":\"stdio\",\"command\":\"srv\"," ++
        "\"args\":[\"-v\"],\"env\":{\"API_KEY\":\"TOKEN_VAR\"}}", &ENVIRON);
    try testing.expectEqual(Transport.stdio, stdio.transport);
    try testing.expectEqualStrings("srv", stdio.argv[0]);
    try testing.expectEqualStrings("-v", stdio.argv[1]);
    try testing.expectEqual(@as(usize, 1), stdio.env.len);
    try testing.expectEqualStrings("API_KEY=s3cret", stdio.env[0]);
    const http = try parse(arena, "web", "{\"transport\":\"http\",\"url\":\"https://mcp.example/" ++
        "x\",\"headers\":{\"authorization\":\"TOKEN_VAR\",\"X-Api-Key\":\"TOKEN_VAR\"}}", &ENVIRON);
    try testing.expectEqualStrings("Authorization", http.headers[0].name);
    try testing.expectEqualStrings("s3cret", http.headers[0].value);
    try testing.expectEqualStrings("X-API-Key", http.headers[1].name);
    // A config with a member this build does not know still reads.
    const newer = try parse(
        arena,
        "files",
        "{\"transport\":\"stdio\",\"command\":\"srv\",\"timeout_ms\":5000}",
        &ENVIRON,
    );
    try testing.expectEqualStrings("srv", newer.argv[0]);
    // Each bad config is refused.
    for ([_][]const u8{
        "{\"transport\":\"pipe\",\"command\":\"x\"}",
        "{\"transport\":\"stdio\"}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"env\":{\"1K\":\"PATH\"}}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"url\":\"http://a\"}",
        "{\"transport\":\"http\",\"url\":\"file:///etc/passwd\"}",
        "{\"transport\":\"http\",\"url\":\"https://a\",\"command\":\"x\"}",
        "{\"transport\":\"http\",\"url\":\"https://a\",\"headers\":{\"Bad Name\":\"TOKEN_VAR\"}}",
        "{\"transport\":\"http\",\"url\":\"https://a\",\"headers\":{\"Cookie\":\"TOKEN_VAR\"}}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"env\":{\"K\":\"not a name\"}}",
        "not json",
    }) |text| try testing.expectError(error.Config, parse(arena, "s", text, &ENVIRON));
    try testing.expectError(
        error.Config,
        parse(arena, "", "{\"transport\":\"stdio\",\"command\":\"x\"}", &ENVIRON),
    );
    // Past the item and byte bounds.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "{\"transport\":\"stdio\",\"command\":\"x\",\"args\":[");
    for (0..CONFIG_ITEMS_MAX + 1) |index|
        try many.appendSlice(arena, if (index == 0) "\"a\"" else ",\"a\"");
    try many.appendSlice(arena, "]}");
    try testing.expectError(error.Limit, parse(arena, "s", many.items, &ENVIRON));
    const big = try arena.alloc(u8, CONFIG_BYTES_MAX + 1);
    @memset(big, ' ');
    try testing.expectError(error.Limit, parse(arena, "s", big, &ENVIRON));
}

fn temp_path(buffer: []u8, tmp: *std.testing.TmpDir, name: []const u8) ![:0]const u8 {
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &real);
    return std.mem.printSentinel(buffer, "{s}/{s}", .{ real[0..length], name }, 0);
}

test "mcp config: values come from the host environment by name; a stdio server inherits nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // No PATH, HOME or provider key reaches the child: only the named variable.
    const server = try parse(
        arena,
        "s",
        "{\"transport\":\"stdio\",\"command\":\"/bin/srv\",\"env\":{\"KEY\":\"TOKEN_VAR\"}}",
        &ENVIRON,
    );
    try testing.expectEqual(@as(usize, 1), server.env.len);
    try testing.expectEqualStrings("KEY=s3cret", server.env[0]);
    // A missing, empty or invalid value fails the start, for env and for headers.
    for ([_][]const u8{ "MISSING_VAR", "EMPTY_VAR", "BAD_VAR" }) |name| {
        const stdio = try arena.print(
            "{{\"transport\":\"stdio\",\"command\":\"x\",\"env\":{{\"K\":\"{s}\"}}}}",
            .{name},
        );
        try testing.expectError(error.Variable, parse(arena, "s", stdio, &ENVIRON));
        const http = try arena.print(
            "{{\"transport\":\"http\",\"url\":\"https://a\",\"headers\":{{\"X-API-Key\":\"{s}\"" ++
                "}}}}",
            .{name},
        );
        try testing.expectError(error.Variable, parse(arena, "s", http, &ENVIRON));
    }
    // The failure text holds no value.
    const why = protocol.error_text(error.Variable);
    for (ENVIRON) |entry| {
        const value = entry[std.mem.findScalar(u8, entry, '=').? + 1 ..];
        if (value.len > 0) try testing.expect(std.mem.find(u8, why, value) == null);
    }
}

test "mcp store: only trusted and enabled rows load, by id" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try temp_path(&buffer, &tmp, "mcp.db");
    var refusal: store.Refusal = .{};
    var db = try open_store(path, &refusal);
    defer db.close();

    try db.exec(
        \\INSERT INTO mcp_config VALUES ('/p','b','{}',1,1),('/p','a','{}',1,1),('/p','c','{}',0,1),
        \\('/p','d','{}',1,0),('/q','e','{}',1,1)
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rows = try load_enabled(arena_state.allocator(), db, "/p");
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("a", rows[0].id);
    try testing.expectEqualStrings("b", rows[1].id);
}
