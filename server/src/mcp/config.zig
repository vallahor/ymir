//! MCP server configuration and consent. Servers are rows of `mcp_config` in `<state>/mcp.db`
//! per project root; a server starts only when its row is trusted and enabled. The stored
//! config names environment variables for `env` and `headers`, never secrets: the values are
//! read from the server's environment at load time. No model tool writes these rows.
//!
//! The database is the user's own: before SQLite opens it, the file and its folder must be the
//! user's, not links, and the file must have no group or other access (it is made with mode
//! 0600). On Windows the same holds through the owner and the DACL (`store_windows.zig`).

const std = @import("std");
const builtin = @import("builtin");
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const protocol = @import("protocol.zig");
const store_windows = @import("store_windows.zig");

const IS_WINDOWS = builtin.os.tag == .windows;
const IS_LINUX = builtin.os.tag == .linux;

pub const Error = protocol.Error;

/// The most servers that start for one project root.
pub const CONFIGS_MAX: u32 = 16;
pub const CONFIG_BYTES_MAX: u32 = 64 * 1024;
/// The most args, env entries and headers of one server together.
pub const CONFIG_ITEMS_MAX: u32 = 256;
pub const ID_BYTES_MAX: u32 = 128;
/// Variables every stdio server gets from the server's environment when they are set: the
/// program search path and the home folder.
pub const BASE_ENV = [_][]const u8{ "PATH", "HOME" };

pub const Transport = enum { stdio, http };

/// The URL schemes of an HTTP server.
const Scheme = enum { http, https };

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
pub fn parse(arena: std.mem.Allocator, id: []const u8, text: []const u8, environ: []const []const u8) Error!Server {
    if (id.len == 0 or id.len > ID_BYTES_MAX) return error.Config;
    if (text.len > CONFIG_BYTES_MAX) return error.Limit;
    const stored = std.json.parseFromSliceLeaky(Stored, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Config,
    };
    const items = stored.args.len + stored.env.map.count() + stored.headers.map.count();
    if (items > CONFIG_ITEMS_MAX) return error.Limit;
    switch (stored.transport) {
        .stdio => {
            if (stored.command.len == 0 or stored.url.len > 0 or stored.headers.map.count() > 0) return error.Config;
            const argv = try arena.alloc([]const u8, 1 + stored.args.len);
            argv[0] = stored.command;
            @memcpy(argv[1..], stored.args);
            var env: std.ArrayList([]const u8) = .empty;
            for (BASE_ENV) |name| {
                if (stored.env.map.contains(name)) continue;
                if (lookup(environ, name)) |value| try env.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ name, value }));
            }
            var it = stored.env.map.iterator();
            while (it.next()) |entry| {
                if (!variable_name(entry.key_ptr.*)) return error.Config;
                const value = lookup(environ, entry.value_ptr.*) orelse return error.Config;
                try env.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ entry.key_ptr.*, value }));
            }
            return .{ .id = id, .transport = .stdio, .argv = argv, .env = env.items };
        },
        .http => {
            if (stored.command.len > 0 or stored.args.len > 0 or stored.env.map.count() > 0) return error.Config;
            const uri = std.Uri.parse(stored.url) catch return error.Config;
            _ = std.meta.stringToEnum(Scheme, uri.scheme) orelse return error.Config;
            if (uri.host == null) return error.Config;
            const headers = try arena.alloc(Header, stored.headers.map.count());
            var it = stored.headers.map.iterator();
            var index: usize = 0;
            while (it.next()) |entry| : (index += 1) {
                if (!header_name(entry.key_ptr.*)) return error.Config;
                const value = lookup(environ, entry.value_ptr.*) orelse return error.Config;
                if (std.mem.findAny(u8, value, "\r\n\x00") != null) return error.Config;
                headers[index] = .{ .name = entry.key_ptr.*, .value = value };
            }
            return .{ .id = id, .transport = .http, .url = stored.url, .headers = headers };
        },
    }
}

fn lookup(environ: []const []const u8, name: []const u8) ?[]const u8 {
    if (!variable_name(name)) return null;
    for (environ) |entry| {
        if (entry.len > name.len and entry[name.len] == '=' and std.mem.startsWith(u8, entry, name)) return entry[name.len + 1 ..];
    }
    return null;
}

fn variable_name(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    return true;
}

fn header_name(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-')) return false;
    return true;
}

pub const Row = struct { id: []const u8, config: []const u8 };

/// The trusted and enabled servers of `root`, by id, at most `CONFIGS_MAX`.
pub fn load_enabled(arena: std.mem.Allocator, db: sqlite.Db, root: []const u8) (sqlite.Error || error{OutOfMemory})![]Row {
    var statement = try db.prepare("SELECT id, config FROM mcp_config WHERE root = ?1 AND trusted = 1 AND enabled = 1 ORDER BY id LIMIT 16");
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

pub const OpenError = store.OpenError || error{
    /// The file or its folder is a link, another user's, or open to others.
    Unsafe,
};

/// Opens `<state>/mcp.db` after the owner checks; a missing file is made with mode 0600.
pub fn open_store(path: [:0]const u8, refusal: *store.Refusal) OpenError!sqlite.Db {
    if (IS_WINDOWS) {
        store_windows.check_or_create(std.fs.path.dirname(path) orelse ".", path) catch return error.Unsafe;
        return store.open(.mcp, path, .read_write, refusal);
    }
    const c = std.c;
    const uid = c.getuid();
    const folder = std.fs.path.dirname(path) orelse ".";
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder_z = std.fmt.bufPrintSentinel(&folder_buffer, "{s}", .{folder}, 0) catch return error.Unsafe;
    const parent = meta_of(folder_z) orelse return error.Unsafe;
    if (parent.mode & c.S.IFMT != c.S.IFDIR or parent.uid != uid or parent.mode & 0o022 != 0) return error.Unsafe;
    if (meta_of(path)) |file| {
        if (file.mode & c.S.IFMT != c.S.IFREG or file.uid != uid or file.mode & 0o077 != 0) return error.Unsafe;
    } else {
        const fd = c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return error.Unsafe;
        _ = c.close(fd);
    }
    return store.open(.mcp, path, .read_write, refusal);
}

const Meta = struct { mode: u32, uid: u32 };

fn meta_of(path: [*:0]const u8) ?Meta {
    const c = std.c;
    if (IS_LINUX) {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
        if (c.statx(c.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, mask, &status) != 0) return null;
        return .{ .mode = status.mode, .uid = status.uid };
    }
    var status: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path, &status, c.AT.SYMLINK_NOFOLLOW) != 0) return null;
    return .{ .mode = @intCast(status.mode), .uid = status.uid };
}

const testing = std.testing;

const ENVIRON = [_][]const u8{ "PATH=/usr/bin:/bin", "TOKEN_VAR=s3cret", "HOME=/home/u" };

test "mcp config: stored configs resolve at the boundary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stdio = try parse(arena, "files", "{\"transport\":\"stdio\",\"command\":\"srv\",\"args\":[\"-v\"],\"env\":{\"API_KEY\":\"TOKEN_VAR\"}}", &ENVIRON);
    try testing.expectEqual(Transport.stdio, stdio.transport);
    try testing.expectEqualStrings("srv", stdio.argv[0]);
    try testing.expectEqualStrings("-v", stdio.argv[1]);
    try testing.expectEqualStrings("PATH=/usr/bin:/bin", stdio.env[0]);
    try testing.expectEqualStrings("HOME=/home/u", stdio.env[1]);
    try testing.expectEqualStrings("API_KEY=s3cret", stdio.env[2]);
    const http = try parse(arena, "web", "{\"transport\":\"http\",\"url\":\"https://mcp.example/x\",\"headers\":{\"Authorization\":\"TOKEN_VAR\"}}", &ENVIRON);
    try testing.expectEqualStrings("s3cret", http.headers[0].value);
    // Each bad config is refused.
    for ([_][]const u8{
        "{\"transport\":\"pipe\",\"command\":\"x\"}",
        "{\"transport\":\"stdio\"}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"secret\":\"y\"}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"env\":{\"K\":\"MISSING_VAR\"}}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"env\":{\"1K\":\"PATH\"}}",
        "{\"transport\":\"stdio\",\"command\":\"x\",\"url\":\"http://a\"}",
        "{\"transport\":\"http\",\"url\":\"file:///etc/passwd\"}",
        "{\"transport\":\"http\",\"url\":\"https://a\",\"command\":\"x\"}",
        "{\"transport\":\"http\",\"url\":\"https://a\",\"headers\":{\"Bad Name\":\"PATH\"}}",
        "not json",
    }) |text| try testing.expectError(error.Config, parse(arena, "s", text, &ENVIRON));
    try testing.expectError(error.Config, parse(arena, "", "{\"transport\":\"stdio\",\"command\":\"x\"}", &ENVIRON));
    // Past the item and byte bounds.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "{\"transport\":\"stdio\",\"command\":\"x\",\"args\":[");
    for (0..CONFIG_ITEMS_MAX + 1) |index| try many.appendSlice(arena, if (index == 0) "\"a\"" else ",\"a\"");
    try many.appendSlice(arena, "]}");
    try testing.expectError(error.Limit, parse(arena, "s", many.items, &ENVIRON));
    const big = try arena.alloc(u8, CONFIG_BYTES_MAX + 1);
    @memset(big, ' ');
    try testing.expectError(error.Limit, parse(arena, "s", big, &ENVIRON));
}

fn temp_path(buffer: []u8, tmp: *std.testing.TmpDir, name: []const u8) ![:0]const u8 {
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &real);
    return std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ real[0..length], name }, 0);
}

test "mcp store: only trusted and enabled rows load, by id; the file is the user's alone" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try temp_path(&buffer, &tmp, "mcp.db");
    var refusal: store.Refusal = .{};
    var db = try open_store(path, &refusal);
    defer db.close();
    const meta = meta_of(path).?;
    try testing.expectEqual(@as(u32, 0o600), meta.mode & 0o777);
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

test "mcp store (Windows): a new store passes the owner and DACL checks; a folder is refused" {
    if (!IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try temp_path(&buffer, &tmp, "mcp.db");
    var refusal: store.Refusal = .{};
    var db = try open_store(path, &refusal);
    db.close();
    // Opened again: the checks still pass.
    var again = try open_store(path, &refusal);
    again.close();
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(error.Unsafe, open_store(try temp_path(&folder_buffer, &tmp, "folder"), &refusal));
}

test "mcp store: a link, or a file open to others, is refused" {
    if (IS_WINDOWS) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var refusal: store.Refusal = .{};
    const open_path = try temp_path(&buffer, &tmp, "open.db");
    const fd = std.c.open(open_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
    try testing.expect(fd >= 0);
    _ = std.c.close(fd);
    _ = std.c.chmod(open_path, 0o644);
    try testing.expectError(error.Unsafe, open_store(open_path, &refusal));
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link_path = try temp_path(&link_buffer, &tmp, "link.db");
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(open_path, link_path));
    try testing.expectError(error.Unsafe, open_store(link_path, &refusal));
}
