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

/// The most bytes of a config that `install` or `configure` accepts.
pub const INPUT_BYTES_MAX: u32 = 32 * 1024;
/// The most nested objects and arrays of such a config.
const INPUT_DEPTH_MAX: u32 = 8;
const INPUT_ARGS_MAX: u32 = 64;
/// The most `env` or `headers` entries of such a config.
const INPUT_REFS_MAX: u32 = 32;
const NAME_BYTES_MAX: u32 = 128;
const ARGUMENT_BYTES_MAX: u32 = 2048;
const PORT_MAX: u32 = 65535;

/// The changes of the user's MCP controls; each one is a single transaction on one row.
pub const Change = enum { install, configure, trust, enable, disable };

/// Why an id, a config or a store change is refused; `refusal_text` gives the user's text.
pub const WriteError = error{
    IdInvalid,
    InputSize,
    InputDepth,
    InputShape,
    InputItems,
    Argument,
    EnvironmentName,
    HeaderReference,
    HeaderName,
    HeaderDuplicate,
    HeaderKind,
    Stdio,
    Http,
    Transport,
    Begin,
    Read,
    Exists,
    CountLimit,
    NotInstalled,
    Untrusted,
    Transaction,
    StoredId,
    Inspection,
};

pub fn refusal_text(err: WriteError) []const u8 {
    return switch (err) {
        error.IdInvalid => "MCP ID is invalid",
        error.InputSize => "MCP configuration exceeds the size limit",
        error.InputDepth => "MCP configuration is too deep",
        error.InputShape => "MCP configuration must match the documented JSON object",
        error.InputItems => "MCP configuration has too many arguments or references",
        error.Argument => "MCP argument is invalid",
        error.EnvironmentName => "MCP environment entries must reference environment " ++
            "variable names",
        error.HeaderReference => "MCP headers must reference environment variable names",
        error.HeaderName => "MCP header name is invalid",
        error.HeaderDuplicate => "MCP header name is duplicated",
        error.HeaderKind => "MCP only supports explicit Authorization or X-API-Key " ++
            "header references",
        error.Stdio => "MCP stdio requires an absolute executable and no HTTP settings",
        error.Http => "MCP HTTP requires a safe URL and no stdio settings",
        error.Transport => "MCP transport must be stdio or http",
        error.Begin => "MCP transaction failed",
        error.Read => "MCP configuration cannot be read",
        error.Exists => "MCP configuration already exists; use configure",
        error.CountLimit => "MCP configuration count limit reached",
        error.NotInstalled => "MCP configuration is not installed for this working tree",
        error.Untrusted => "MCP requires explicit trust of the current configuration",
        error.Transaction => "MCP configuration transaction failed",
        error.StoredId => "MCP stored ID is invalid",
        error.Inspection => "MCP configuration inspection failed",
    };
}

const NameKind = enum { variable, id };

/// A variable name, or with `.id` a server id (digits first, `-` and `.` also allowed).
fn valid_name(name: []const u8, kind: NameKind) bool {
    if (name.len == 0 or name.len > NAME_BYTES_MAX) return false;
    for (name, 0..) |byte, index| {
        if (std.ascii.isAlphabetic(byte) or byte == '_') continue;
        if (std.ascii.isDigit(byte) and (kind == .id or index > 0)) continue;
        if (kind == .id and (byte == '-' or byte == '.')) continue;
        return false;
    }
    return true;
}

pub fn valid_id(id: []const u8) bool {
    return valid_name(id, .id);
}

fn safe_text(text: []const u8, bytes_max: u32) bool {
    if (text.len > bytes_max) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

/// The hosts that plain HTTP may name.
const Loopback = enum { localhost, @"127.0.0.1", @"[::1]" };

/// An exact origin with an optional path: no user info, query, fragment, escapes or implicit
/// credentials; plain HTTP only to a literal loopback host.
fn safe_url(url: []const u8) bool {
    if (!safe_text(url, ARGUMENT_BYTES_MAX)) return false;
    if (std.mem.findAny(u8, url, "@?#%\\") != null) return false;
    const plain = std.mem.startsWith(u8, url, "http://");
    if (!plain and !std.mem.startsWith(u8, url, "https://")) return false;
    const rest = url[if (plain) "http://".len else "https://".len..];
    const authority = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    if (authority.len == 0) return false;
    var host = authority;
    var port: []const u8 = "";
    if (std.mem.startsWith(u8, host, "[")) {
        if (!std.mem.startsWith(u8, host, "[::1]")) return false;
        host = "[::1]";
        port = authority[host.len..];
    } else {
        if (std.mem.findScalar(u8, host, ':')) |colon| {
            port = host[colon..];
            host = host[0..colon];
        }
        if (host.len == 0) return false;
        for (host) |byte| {
            const allowed = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or
                byte == '.' or byte == '-';
            if (!allowed) return false;
        }
        if (host[0] == '.' or host[host.len - 1] == '.') return false;
        if (std.mem.find(u8, host, "..") != null) return false;
    }
    if (port.len > 0) {
        if (port.len < 2 or port[0] != ':') return false;
        var number: u32 = 0;
        for (port[1..]) |byte| {
            if (!std.ascii.isDigit(byte)) return false;
            number = number * 10 + (byte - '0');
            if (number > PORT_MAX) return false;
        }
        if (number == 0) return false;
    }
    if (plain and std.meta.stringToEnum(Loopback, host) == null) return false;
    return true;
}

/// The config as the user writes it; absent and null members read as empty.
const Input = struct {
    transport: ?[]const u8 = null,
    command: ?[]const u8 = null,
    args: ?[]const []const u8 = null,
    env: ?std.json.ArrayHashMap([]const u8) = null,
    url: ?[]const u8 = null,
    headers: ?std.json.ArrayHashMap([]const u8) = null,
};

/// Checks a config that the user gives to `install` or `configure` and returns its stored
/// form (`Stored`, every member written, in its order).
pub fn encode_input(
    arena: std.mem.Allocator,
    text: []const u8,
) (WriteError || error{OutOfMemory})![]const u8 {
    if (text.len == 0 or text.len > INPUT_BYTES_MAX) return error.InputSize;
    // Bound the nesting before the parser allocates. Brackets in strings are not structure.
    var depth: i32 = 0;
    var quoted = false;
    var escaped = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
            continue;
        }
        switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > INPUT_DEPTH_MAX) return error.InputDepth;
            },
            '}', ']' => depth -= 1,
            else => {},
        }
    }
    const input = std.json.parseFromSliceLeaky(Input, arena, text, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InputShape,
    };
    const stored: Stored = .{
        .transport = .stdio,
        .command = input.command orelse "",
        .args = input.args orelse &.{},
        .env = input.env orelse .{},
        .url = input.url orelse "",
        .headers = input.headers orelse .{},
    };
    if (stored.args.len > INPUT_ARGS_MAX or stored.env.map.count() > INPUT_REFS_MAX or
        stored.headers.map.count() > INPUT_REFS_MAX) return error.InputItems;
    for (stored.args) |arg| if (!safe_text(arg, ARGUMENT_BYTES_MAX)) return error.Argument;
    var env = stored.env.map.iterator();
    while (env.next()) |entry| {
        if (!valid_name(entry.key_ptr.*, .variable) or !valid_name(entry.value_ptr.*, .variable))
            return error.EnvironmentName;
    }
    var seen: std.EnumSet(HeaderName) = .empty;
    var headers = stored.headers.map.iterator();
    while (headers.next()) |entry| {
        const name = entry.key_ptr.*;
        if (!valid_name(entry.value_ptr.*, .variable) or !safe_text(name, NAME_BYTES_MAX) or
            name.len == 0) return error.HeaderReference;
        for (name) |byte| {
            if (!(std.ascii.isAlphanumeric(byte) or byte == '-')) return error.HeaderName;
        }
        // Only the two known names are kept: any other name is refused below at once.
        const known = HeaderName.parse(name);
        if (known != null and seen.contains(known.?)) return error.HeaderDuplicate;
        seen.insert(known orelse return error.HeaderKind);
    }
    const transport = std.meta.stringToEnum(
        Transport,
        input.transport orelse "",
    ) orelse return error.Transport;
    switch (transport) {
        .stdio => if (!std.fs.path.isAbsolute(stored.command) or
            !safe_text(stored.command, ARGUMENT_BYTES_MAX) or stored.url.len > 0 or
            stored.headers.map.count() > 0) return error.Stdio,
        .http => if (!safe_url(stored.url) or stored.command.len > 0 or stored.args.len > 0 or
            stored.env.map.count() > 0) return error.Http,
    }
    var encoded = stored;
    encoded.transport = transport;
    return std.json.Stringify.valueAlloc(arena, encoded, .{});
}

/// Runs `sql` with `texts` bound in order; false when it fails.
fn run_sql(db: sqlite.Db, sql: []const u8, texts: []const []const u8) bool {
    var statement = db.prepare(sql) catch return false;
    defer statement.finalize();
    for (texts, 1..) |text, index| statement.bind_text(@intCast(index), text) catch return false;
    _ = statement.step() catch return false;
    return true;
}

/// Changes the row of server `id` under `root` in one immediate transaction. `encoded`: the
/// stored config of `install` and `configure`. Configure revokes trust and disables; enable
/// needs trust.
pub fn change(
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
    action: Change,
    encoded: []const u8,
) WriteError!void {
    std.debug.assert(valid_id(id));
    db.begin_immediate() catch return error.Begin;
    var committed = false;
    defer if (!committed) db.rollback();
    var found = false;
    var trusted = false;
    {
        var query = db.prepare("SELECT trusted FROM mcp_config WHERE root = ?1 AND id = ?2") catch
            return error.Read;
        defer query.finalize();
        query.bind_text(1, root) catch return error.Read;
        query.bind_text(2, id) catch return error.Read;
        found = query.step() catch return error.Read;
        trusted = found and query.column_int(0) != 0;
    }
    if (action == .install) {
        if (found) return error.Exists;
        var count = db.prepare("SELECT count(*) FROM mcp_config WHERE root = ?1") catch
            return error.CountLimit;
        defer count.finalize();
        count.bind_text(1, root) catch return error.CountLimit;
        const row = count.step() catch return error.CountLimit;
        if (row and count.column_int(0) >= CONFIGS_MAX) return error.CountLimit;
    } else if (!found) return error.NotInstalled;
    const done = switch (action) {
        .install => run_sql(
            db,
            "INSERT INTO mcp_config(root, id, config) VALUES (?1, ?2, ?3)",
            &.{ root, id, encoded },
        ),
        .configure => run_sql(
            db,
            "UPDATE mcp_config SET config = ?1, trusted = 0, enabled = 0 " ++
                "WHERE root = ?2 AND id = ?3",
            &.{ encoded, root, id },
        ),
        .trust => run_sql(
            db,
            "UPDATE mcp_config SET trusted = 1 WHERE root = ?1 AND id = ?2",
            &.{ root, id },
        ),
        .enable => enable: {
            if (!trusted) return error.Untrusted;
            break :enable run_sql(
                db,
                "UPDATE mcp_config SET enabled = 1 WHERE root = ?1 AND id = ?2",
                &.{ root, id },
            );
        },
        .disable => run_sql(
            db,
            "UPDATE mcp_config SET enabled = 0 WHERE root = ?1 AND id = ?2",
            &.{ root, id },
        ),
    };
    if (!done) return error.Transaction;
    db.commit() catch return error.Transaction;
    committed = true;
}

const PatchField = enum { transport, command, args, env, url, headers };

/// Merges a partial JSON object (`patch_json`) onto an existing stored server JSON
/// and validates + canonically encodes the merged configuration via `encode_input`.
pub fn merge_patch(
    arena: std.mem.Allocator,
    existing_json: []const u8,
    patch_json: []const u8,
) (WriteError || error{OutOfMemory})![]const u8 {
    if (patch_json.len == 0 or patch_json.len > INPUT_BYTES_MAX) return error.InputSize;
    var depth: i32 = 0;
    var quoted = false;
    var escaped = false;
    for (patch_json) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                quoted = false;
            }
        } else if (byte == '"') {
            quoted = true;
        } else if (byte == '{' or byte == '[') {
            depth += 1;
            if (depth > INPUT_DEPTH_MAX) return error.InputDepth;
        } else if (byte == '}' or byte == ']') {
            depth -= 1;
        }
    }

    var base = std.json.parseFromSlice(std.json.Value, arena, existing_json, .{}) catch
        return error.Read;
    defer base.deinit();
    if (base.value != .object) return error.Read;

    var patch = std.json.parseFromSlice(std.json.Value, arena, patch_json, .{}) catch
        return error.InputShape;
    defer patch.deinit();
    if (patch.value != .object) return error.InputShape;

    var it = patch.value.object.iterator();
    while (it.next()) |entry| {
        if (std.meta.stringToEnum(PatchField, entry.key_ptr.*) == null) {
            return error.InputShape;
        }
        try base.value.object.put(base.arena.allocator(), entry.key_ptr.*, entry.value_ptr.*);
    }

    var merged_buf: std.Io.Writer.Allocating = .init(arena);
    defer merged_buf.deinit();
    std.json.Stringify.value(base.value, .{}, &merged_buf.writer) catch return error.OutOfMemory;
    return encode_input(arena, merged_buf.written());
}

/// Applies a partial JSON patch to an existing MCP server row under `root` in one immediate
/// transaction, revoking trust and disabling the server.
pub fn edit(
    arena: std.mem.Allocator,
    db: sqlite.Db,
    root: []const u8,
    id: []const u8,
    patch_json: []const u8,
) (WriteError || error{OutOfMemory})!void {
    std.debug.assert(valid_id(id));
    db.begin_immediate() catch return error.Begin;
    var committed = false;
    defer if (!committed) db.rollback();

    const existing: []const u8 = blk: {
        var query = db.prepare("SELECT config FROM mcp_config WHERE root = ?1 AND id = ?2") catch
            return error.Read;
        defer query.finalize();
        query.bind_text(1, root) catch return error.Read;
        query.bind_text(2, id) catch return error.Read;
        const found = query.step() catch return error.Read;
        if (!found) return error.NotInstalled;
        break :blk try arena.dupe(u8, query.column_text(0));
    };

    const encoded = try merge_patch(arena, existing, patch_json);
    const done = run_sql(
        db,
        "UPDATE mcp_config SET config = ?1, trusted = 0, enabled = 0 WHERE root = ?2 AND id = ?3",
        &.{ encoded, root, id },
    );
    if (!done) return error.Transaction;
    db.commit() catch return error.Transaction;
    committed = true;
}

/// The servers of `root` as JSON: id, trusted and enabled only; never the command, the URL,
/// the arguments or the variable names.
pub fn inspect(
    arena: std.mem.Allocator,
    db: sqlite.Db,
    root: []const u8,
) (WriteError || error{OutOfMemory})![]const u8 {
    var query = db.prepare("SELECT substr(id, 1, 129), trusted, enabled FROM mcp_config " ++
        "WHERE root = ?1 ORDER BY id LIMIT 17") catch return error.Inspection;
    defer query.finalize();
    query.bind_text(1, root) catch return error.Inspection;
    var text: std.ArrayList(u8) = .empty;
    try text.append(arena, '[');
    var count: u32 = 0;
    while (query.step() catch return error.Inspection) {
        const id = query.column_text(0);
        // A valid id needs no JSON escape.
        if (!valid_id(id)) return error.StoredId;
        count += 1;
        if (count > CONFIGS_MAX) return error.Inspection;
        if (count > 1) try text.append(arena, ',');
        try text.print(arena, "{{\"id\":\"{s}\",\"trusted\":{},\"enabled\":{}}}", .{
            id,
            query.column_int(1) != 0,
            query.column_int(2) != 0,
        });
    }
    try text.append(arena, ']');
    return text.items;
}

comptime {
    std.debug.assert(CONFIGS_MAX == 16);
    std.debug.assert(INPUT_BYTES_MAX <= CONFIG_BYTES_MAX);
    std.debug.assert(INPUT_ARGS_MAX + 2 * INPUT_REFS_MAX <= CONFIG_ITEMS_MAX);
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
    // skip: requires POSIX (not supported on Windows).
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

test "mcp config: each refused input names its rule; an accepted one is stored whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "{\"transport\":\"stdio\",\"command\":\"/x\",\"args\":[");
    for (0..INPUT_ARGS_MAX + 1) |index|
        try many.appendSlice(arena, if (index == 0) "\"a\"" else ",\"a\"");
    try many.appendSlice(arena, "]}");
    const http = "{\"transport\":\"http\",\"url\":\"https://a\",\"headers\":";
    const stdio = "{\"transport\":\"stdio\",\"command\":\"/x\",";
    const web = "{\"transport\":\"http\",\"url\":";
    for ([_]struct { input: []const u8, err: WriteError }{
        .{ .input = "", .err = error.InputSize },
        .{ .input = "[[[[[[[[[]]]]]]]]]", .err = error.InputDepth },
        .{ .input = stdio ++ "\"extra\":1}", .err = error.InputShape },
        .{ .input = "[]", .err = error.InputShape },
        .{ .input = many.items, .err = error.InputItems },
        .{ .input = stdio ++ "\"args\":[\"a\\nb\"]}", .err = error.Argument },
        .{ .input = stdio ++ "\"env\":{\"1A\":\"B\"}}", .err = error.EnvironmentName },
        .{ .input = http ++ "{\"Authorization\":\"bad name\"}}", .err = error.HeaderReference },
        .{ .input = http ++ "{\"X_Key\":\"TOKEN\"}}", .err = error.HeaderName },
        .{
            .input = http ++ "{\"Authorization\":\"A\",\"authorization\":\"B\"}}",
            .err = error.HeaderDuplicate,
        },
        .{ .input = http ++ "{\"Cookie\":\"TOKEN\"}}", .err = error.HeaderKind },
        .{ .input = "{\"transport\":\"stdio\",\"command\":\"srv\"}", .err = error.Stdio },
        .{ .input = stdio ++ "\"url\":\"https://a\"}", .err = error.Stdio },
        .{ .input = "{\"transport\":\"http\",\"url\":\"http://example.com\"}", .err = error.Http },
        .{ .input = "{\"transport\":\"http\",\"url\":\"https://u@a\"}", .err = error.Http },
        .{ .input = "{\"transport\":\"http\",\"url\":\"https://a:0\"}", .err = error.Http },
        .{ .input = web ++ "\"https://a\",\"command\":\"/x\"}", .err = error.Http },
        .{ .input = "{\"transport\":\"pipe\",\"command\":\"/x\"}", .err = error.Transport },
        .{ .input = "{\"command\":\"/x\"}", .err = error.Transport },
    }) |case| try testing.expectError(case.err, encode_input(arena, case.input));
    try testing.expectEqualStrings(
        "MCP only supports explicit Authorization or X-API-Key header references",
        refusal_text(error.HeaderKind),
    );
    try testing.expectEqualStrings(
        "{\"transport\":\"http\",\"command\":\"\",\"args\":[],\"env\":{}," ++
            "\"url\":\"http://127.0.0.1:8080/mcp\",\"headers\":{\"X-API-Key\":\"TOKEN\"}}",
        try encode_input(arena, "{\"transport\":\"http\",\"url\":\"http://127.0.0.1:8080/mcp\"," ++
            "\"headers\":{\"X-API-Key\":\"TOKEN\"},\"command\":null}"),
    );
}

test "mcp config: edit merges partial fields, rejects unknown server, and revokes trust" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try temp_path(&path_buf, &tmp, "mcp_edit.db");
    var refusal: store.Refusal = .{};
    var db = try open_store(db_path, &refusal);
    defer db.close();
    const root = "/work/demo";
    // Unknown server is rejected.
    try testing.expectError(
        error.NotInstalled,
        edit(arena, db, root, "missing", "{\"args\":[\"--fast\"]}"),
    );

    // Install, trust, and enable a stdio server.
    const initial = try encode_input(
        arena,
        "{\"transport\":\"stdio\",\"command\":\"/usr/bin/mcp-srv\"," ++
            "\"args\":[\"--port\",\"1\"],\"env\":{\"A\":\"VAR_A\"}}",
    );
    try change(db, root, "srv", .install, initial);
    try change(db, root, "srv", .trust, "");
    try change(db, root, "srv", .enable, "");

    const before_rows = try load_enabled(arena, db, root);
    try testing.expectEqual(@as(usize, 1), before_rows.len);

    // Partial edit updates args and env while preserving transport and command, and revokes trust.
    try edit(arena, db, root, "srv", "{\"args\":[\"--port\",\"2\"],\"env\":{\"B\":\"VAR_B\"}}");
    try testing.expectEqual(@as(usize, 0), (try load_enabled(arena, db, root)).len);
    try testing.expectError(error.Untrusted, change(db, root, "srv", .enable, ""));

    // Re-trust and enable to verify merged fields persisted intact.
    try change(db, root, "srv", .trust, "");
    try change(db, root, "srv", .enable, "");
    const after_rows = try load_enabled(arena, db, root);
    try testing.expectEqual(@as(usize, 1), after_rows.len);
    const env = [_][]const u8{"VAR_B=secret"};
    const parsed = try parse(arena, "srv", after_rows[0].config, &env);
    try testing.expectEqual(Transport.stdio, parsed.transport);
    try testing.expectEqual(@as(usize, 3), parsed.argv.len);
    try testing.expectEqualStrings("/usr/bin/mcp-srv", parsed.argv[0]);
    try testing.expectEqualStrings("--port", parsed.argv[1]);
    try testing.expectEqualStrings("2", parsed.argv[2]);
    try testing.expectEqual(@as(usize, 1), parsed.env.len);
    try testing.expectEqualStrings("B=secret", parsed.env[0]);
}

test "mcp config: merge_patch inserts new keys via base.arena without mutating caller allocator" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const merged = try merge_patch(
        arena,
        "{\"transport\":\"stdio\",\"command\":\"/usr/bin/mcp-srv\",\"args\":[]}",
        "{\"env\":{\"TOKEN\":\"MY_TOKEN\"}}",
    );
    try testing.expect(std.mem.find(u8, merged, "\"TOKEN\":\"MY_TOKEN\"") != null);
    try testing.expect(std.mem.find(u8, merged, "\"command\":\"/usr/bin/mcp-srv\"") != null);
}
