//! The language server of a file, from the language table: the table entry that reads the
//! file (its extensions or file names), that entry's `lsp` value, and the command, project
//! markers and init options of the server id (an entry may name a server another entry
//! describes, as `{"id":"typescript"}` does). Also where a program is installed (PATH).
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const languages = @import("../settings/languages.zig");
const json5 = @import("../settings/json5.zig");
const star_match = @import("../policy/rules.zig").star_match;

/// The most PATH folders a program is looked for in.
const PATH_DIRS_MAX: u32 = 256;

pub const Config = struct {
    /// The server id (`lsp.id`): one server per id and root.
    server: []const u8,
    /// The language id the server gets in didOpen (`lsp_id`, else the entry id).
    language: []const u8,
    command: []const []const u8,
    markers: []const []const u8,
    /// Folder names below the workspace that this server does not read implicitly.
    skip: []const []const u8 = &.{},
    /// The `initializationOptions` as JSON text; "null": none.
    init_json: []const u8,
    /// The server's own diagnostics waits (`push_grace_ms`, `pull_grace_ms`); 0: the client's.
    push_grace_ms: u32 = 0,
    pull_grace_ms: u32 = 0,
};

/// The folder name of `skip` that holds `relative`, a path below the workspace; null: none.
pub fn skipped_folder(relative: []const u8, skip: []const []const u8) ?[]const u8 {
    if (skip.len == 0) return null;
    const parent = std.fs.path.dirname(relative) orelse return null;
    var parts = std.mem.tokenizeAny(u8, parent, if (builtin.os.tag == .windows) "/\\" else "/");
    while (parts.next()) |part| {
        for (skip) |folder| {
            if (std.mem.eql(u8, part, folder)) return part;
        }
    }
    return null;
}

/// A file's server, or the one line that says why there is none.
pub const Resolved = union(enum) {
    config: Config,
    missing: []const u8,
};

const LspField = struct {
    id: []const u8 = "",
    markers: ?[]const []const u8 = null,
    skip: ?[]const []const u8 = null,
    command: ?[]const []const u8 = null,
    enabled: ?bool = null,
    init: ?std.json.Value = null,
    push_grace_ms: ?u32 = null,
    pull_grace_ms: ?u32 = null,
};

fn parse_names(arena: Allocator, text: ?[]const u8) Allocator.Error![]const []const u8 {
    const json = text orelse return &.{};
    return std.json.parseFromSliceLeaky(
        []const []const u8,
        arena,
        json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
}

fn parse_lsp(arena: Allocator, entry: *const languages.Entry) Allocator.Error!?LspField {
    const text = entry.get("lsp") orelse return null;
    return std.json.parseFromSliceLeaky(
        LspField,
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// The table entry that reads `path`: an exact file name first, then the extension.
pub fn entry_of_path(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
) Allocator.Error!?*const languages.Entry {
    const base = std.fs.path.basename(path);
    const dot = std.mem.findScalarLast(u8, base, '.');
    for (table.entries) |*entry| {
        for (try parse_names(arena, entry.get("files"))) |name| {
            if (std.mem.eql(u8, name, base)) return entry;
        }
    }
    const extension = base[dot orelse return null ..];
    for (table.entries) |*entry| {
        for (try parse_names(arena, entry.get("extensions"))) |name| {
            if (std.ascii.eqlIgnoreCase(name, extension)) return entry;
        }
    }
    return null;
}

pub const Candidate = struct {
    config: Config,
    priority: usize,
    /// The configured suffix that matched the sample, or empty for an exact file name.
    suffix: []const u8,
};

/// The admitted user and project checks files, in that order.
pub const ChecksFiles = [2][]const u8;
pub const NO_CHECKS: ChecksFiles = .{ "", "" };
const SERVERS_MAX = 256;

const CheckServer = struct {
    id: []const u8,
    enabled: bool = true,
    include: []const []const u8 = &.{},
    command: []const []const u8 = &.{},
    markers: []const []const u8 = &.{},
    skip: []const []const u8 = &.{},
    init: std.json.Value = .null,
    push_grace_ms: u32 = 0,
    pull_grace_ms: u32 = 0,

    fn available(server: CheckServer) bool {
        return server.enabled and server.command.len > 0 and server.command[0].len > 0;
    }

    fn matches(server: CheckServer, path: []const u8) bool {
        const base = std.fs.path.basename(path);
        for (server.include) |pattern| if (star_match(pattern, base)) return true;
        return false;
    }

    fn config(
        server: CheckServer,
        arena: Allocator,
        table: *const languages.Table,
        path: []const u8,
    ) Allocator.Error!Config {
        const defaults = if (table.entries.len == 0) try languages.merge(arena, &.{}) else table.*;
        const fallback: languages.Entry = .{ .id = server.id, .fields = &.{} };
        const entry = try entry_of_path(arena, &defaults, path) orelse &fallback;
        return make_config(arena, server.id, .{
            .markers = server.markers,
            .skip = server.skip,
            .init = server.init,
            .push_grace_ms = server.push_grace_ms,
            .pull_grace_ms = server.pull_grace_ms,
        }, entry, server.command);
    }
};

fn check_servers(arena: Allocator, io: Io, files: ChecksFiles) Allocator.Error![]const CheckServer {
    var servers: std.StringArrayHashMapUnmanaged(CheckServer) = .empty;
    for (files) |file| {
        if (file.len == 0) continue;
        const data = Io.Dir.cwd().readFileAlloc(
            io,
            file,
            arena,
            .limited(json5.BYTES_MAX_DEFAULT),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const document = json5.parse(arena, data, .{}, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (document != .object) continue;
        const entries = document.object.get("servers") orelse continue;
        if (entries != .array or entries.array.items.len > SERVERS_MAX) continue;
        for (entries.array.items) |value| {
            const server = std.json.parseFromValueLeaky(CheckServer, arena, value, .{
                .ignore_unknown_fields = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (server.id.len == 0) continue;
            try servers.put(arena, server.id, server);
        }
    }
    return servers.values();
}

/// All distinct servers that can read the path, in language table order.
pub fn candidates(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
) Allocator.Error![]const Candidate {
    return candidates_from(arena, table, path, &.{});
}

pub fn candidates_with_checks(
    arena: Allocator,
    io: Io,
    files: ChecksFiles,
    table: *const languages.Table,
    path: []const u8,
) Allocator.Error![]const Candidate {
    return candidates_from(arena, table, path, try check_servers(arena, io, files));
}

fn candidates_from(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
    servers: []const CheckServer,
) Allocator.Error![]const Candidate {
    const base = std.fs.path.basename(path);
    const extension = std.fs.path.extension(base);
    var list: std.ArrayList(Candidate) = .empty;
    var seen: std.array_hash_map.String(void) = .empty;
    for (servers, 0..) |server, priority| {
        try seen.put(arena, server.id, {});
        if (!server.available() or !server.matches(path)) continue;
        try list.append(arena, .{
            .config = try server.config(arena, table, path),
            .priority = priority,
            .suffix = extension,
        });
    }
    for (table.entries, 0..) |*entry, priority| {
        if (entry.get("lsp") == null) continue;
        const suffix = try matching_suffix(arena, entry, base, extension) orelse continue;
        const config = switch (try of_entry(arena, table, entry)) {
            .config => |config| config,
            .missing => continue,
        };
        const item = try seen.getOrPut(arena, config.server);
        if (!item.found_existing) try list.append(arena, .{
            .config = config,
            .priority = priority + servers.len,
            .suffix = suffix,
        });
    }
    return list.items;
}

fn matching_suffix(
    arena: Allocator,
    entry: *const languages.Entry,
    base: []const u8,
    extension: []const u8,
) Allocator.Error!?[]const u8 {
    if (extension.len > 0) {
        for (try parse_names(arena, entry.get("extensions"))) |suffix| {
            if (std.ascii.eqlIgnoreCase(suffix, extension)) return suffix;
        }
    }
    for (try parse_names(arena, entry.get("files"))) |name| {
        if (std.mem.eql(u8, name, base)) return "";
    }
    return null;
}

/// The server of a table entry, or why it has none.
pub fn of_entry(
    arena: Allocator,
    table: *const languages.Table,
    entry: *const languages.Entry,
) Allocator.Error!Resolved {
    var lsp = try parse_lsp(arena, entry) orelse return .{ .missing = try arena.print(
        "the language table has no language server for {s}",
        .{entry.id},
    ) };
    // An entry that only names the server takes the rest from the entry that describes it.
    if (lsp.command == null and lsp.id.len > 0) {
        for (table.entries) |*other| {
            const described = try parse_lsp(arena, other) orelse continue;
            if (!std.mem.eql(u8, described.id, lsp.id) or described.command == null) continue;
            lsp.command = described.command;
            if (lsp.enabled == null) lsp.enabled = described.enabled;
            if (lsp.markers == null) lsp.markers = described.markers;
            if (lsp.skip == null) lsp.skip = described.skip;
            if (lsp.init == null) lsp.init = described.init;
            if (lsp.push_grace_ms == null) lsp.push_grace_ms = described.push_grace_ms;
            if (lsp.pull_grace_ms == null) lsp.pull_grace_ms = described.pull_grace_ms;
            break;
        }
    }
    if (!(lsp.enabled orelse true)) return .{ .missing = try arena.print(
        "the language server {s} is disabled in the settings",
        .{if (lsp.id.len == 0) entry.id else lsp.id},
    ) };
    const argv = lsp.command orelse return .{ .missing = try arena.print(
        "the language table gives no command for the language server of {s}",
        .{entry.id},
    ) };
    if (argv.len == 0 or argv[0].len == 0)
        return .{ .missing = try arena.print(
            "the language server command of {s} is empty",
            .{entry.id},
        ) };
    const server = if (lsp.id.len > 0) lsp.id else entry.id;
    return .{ .config = try make_config(arena, server, lsp, entry, argv) };
}

fn make_config(
    arena: Allocator,
    server: []const u8,
    lsp: LspField,
    entry: *const languages.Entry,
    argv: []const []const u8,
) Allocator.Error!Config {
    assert(argv.len > 0);
    const language = if (entry.get("lsp_id")) |text|
        std.json.parseFromSliceLeaky([]const u8, arena, text, .{}) catch entry.id
    else
        entry.id;
    const init_json = if (lsp.init) |value|
        try std.json.Stringify.valueAlloc(arena, value, .{})
    else
        "null";
    return .{
        .server = server,
        .language = language,
        .command = argv,
        .markers = lsp.markers orelse &.{},
        .skip = lsp.skip orelse &.{},
        .init_json = init_json,
        .push_grace_ms = lsp.push_grace_ms orelse 0,
        .pull_grace_ms = lsp.pull_grace_ms orelse 0,
    };
}

pub const Explicit = union(enum) {
    config: Config,
    disabled,
    /// Enabled server IDs in settings order, including programs not installed.
    unknown: []const u8,
};

/// Resolve an explicit server from the checks files or the language table.
pub fn of_server_with_checks(
    arena: Allocator,
    io: Io,
    files: ChecksFiles,
    table: *const languages.Table,
    path: []const u8,
    want: []const u8,
) Allocator.Error!Explicit {
    for (try check_servers(arena, io, files)) |server| {
        if (!std.mem.eql(u8, server.id, want)) continue;
        if (!server.available()) return .disabled;
        return .{ .config = try server.config(arena, table, path) };
    }
    return of_server(arena, table, path, want);
}

/// Resolve a server ID independently of the file's default server.
pub fn of_server(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
    want: []const u8,
) Allocator.Error!Explicit {
    assert(want.len > 0);
    var ids: std.array_hash_map.String(void) = .empty;
    var known = false;
    for (table.entries) |*entry| {
        const lsp = try parse_lsp(arena, entry) orelse continue;
        const server = if (lsp.id.len > 0) lsp.id else entry.id;
        const matches = std.mem.eql(u8, server, want);
        if (matches) known = true;
        // Entries that only name a server share the definition with a command.
        const argv = lsp.command orelse continue;
        const enabled = (lsp.enabled orelse true) and argv.len > 0 and argv[0].len > 0;
        if (matches) {
            if (!enabled) return .disabled;
            const language = (try entry_of_path(arena, table, path)) orelse entry;
            return .{ .config = try make_config(arena, server, lsp, language, argv) };
        }
        if (enabled) try ids.put(arena, server, {});
    }
    if (known) return .disabled;
    return .{ .unknown = try std.mem.join(arena, ", ", ids.keys()) };
}

/// The server of `path`, or why it has none.
pub fn of_path(
    arena: Allocator,
    table: *const languages.Table,
    path: []const u8,
) Allocator.Error!Resolved {
    const entry = try entry_of_path(arena, table, path) orelse return .{ .missing = try arena.print(
        "no language in the language table reads {s}",
        .{std.fs.path.basename(path)},
    ) };
    return of_entry(arena, table, entry);
}

const ServerSummary = struct {
    described: bool = false,
    program: ?[]const u8 = null,
    patterns: std.array_hash_map.String(void) = .empty,
};

/// The enabled server inventory: match patterns, and whether each program can be found.
pub fn server_list(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    table: *const languages.Table,
) Allocator.Error![]const u8 {
    var servers: std.array_hash_map.String(ServerSummary) = .empty;
    var order: std.ArrayList([]const u8) = .empty;
    for (table.entries) |*entry| {
        const lsp = try parse_lsp(arena, entry) orelse continue;
        const id = if (lsp.id.len > 0) lsp.id else entry.id;
        const slot = try servers.getOrPut(arena, id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        const summary = slot.value_ptr;
        const enabled = lsp.enabled orelse true;
        if (lsp.command) |argv| {
            if (!summary.described) {
                summary.described = true;
                if (enabled and argv.len > 0 and argv[0].len > 0) {
                    summary.program = argv[0];
                    try order.append(arena, id);
                }
            }
        }
        if (!enabled) continue;
        for (try parse_names(arena, entry.get("extensions"))) |extension| {
            try summary.patterns.put(arena, try arena.print("*{s}", .{extension}), {});
        }
        for (try parse_names(arena, entry.get("files"))) |name| {
            try summary.patterns.put(arena, name, {});
        }
    }
    var text: std.ArrayList(u8) = .empty;
    for (order.items) |id| {
        const summary = servers.get(id).?;
        const installed = try find_program(arena, io, path_env, summary.program.?) != null;
        if (text.items.len > 0) try text.appendSlice(arena, ", ");
        try text.print(arena, "{s} ({s}){s}", .{
            id,                                      try std.mem.join(arena, " ", summary.patterns.keys()),
            if (installed) "" else " not installed",
        });
    }
    return if (text.items.len > 0) text.items else "none";
}

const LineServer = struct {
    /// `*` and the first extension of the first entry that names the server.
    pattern: ?[]const u8 = null,
    described: bool = false,
    /// The program of the first entry with a command; null: disabled or empty.
    program: ?[]const u8 = null,
};

/// The servers of the table in the order of their first entry: the installed ones with their
/// first pattern, then the ones whose program is not found. The first lsp answer of a session
/// carries it, so a later `server=` names a known server.
pub fn servers_line(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    table: *const languages.Table,
) Allocator.Error![]const u8 {
    var servers: std.array_hash_map.String(LineServer) = .empty;
    for (table.entries) |*entry| {
        const lsp = try parse_lsp(arena, entry) orelse continue;
        const id = if (lsp.id.len > 0) lsp.id else entry.id;
        const slot = try servers.getOrPut(arena, id);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        const server = slot.value_ptr;
        if (server.pattern == null) {
            const extensions = try parse_names(arena, entry.get("extensions"));
            if (extensions.len > 0) server.pattern = try arena.print("*{s}", .{extensions[0]});
        }
        if (server.described) continue;
        const argv = lsp.command orelse continue;
        server.described = true;
        if ((lsp.enabled orelse true) and argv.len > 0 and argv[0].len > 0) {
            server.program = argv[0];
        }
    }
    var have: std.ArrayList([]const u8) = .empty;
    var miss: std.ArrayList([]const u8) = .empty;
    for (servers.keys(), servers.values()) |id, server| {
        const program = server.program orelse continue;
        const pattern = server.pattern orelse continue;
        if (try find_program(arena, io, path_env, program) != null) {
            try have.append(arena, try arena.print("{s} {s}", .{ id, pattern }));
        } else {
            try miss.append(arena, id);
        }
    }
    const installed = if (have.items.len > 0)
        try std.mem.join(arena, ", ", have.items)
    else
        "none installed";
    if (miss.items.len == 0) return arena.print("servers: {s}", .{installed});
    return arena.print("servers: {s}; not installed: {s}", .{
        installed,
        try std.mem.join(arena, ", ", miss.items),
    });
}

/// Where `program` is: itself when it has a path separator, else the first PATH folder that
/// holds it as a file; null: not installed. Package-local tools such as `node_modules/.bin/tsc`
/// are found only when their directory is on PATH.
pub fn find_program(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    program: []const u8,
) Allocator.Error!?[]const u8 {
    assert(program.len > 0);
    if (std.mem.findScalar(
        u8,
        program,
        '/',
    ) != null or std.mem.findScalar(u8, program, '\\') != null) {
        return if (is_file(io, program)) program else null;
    }
    var folders = std.mem.tokenizeScalar(u8, path_env, std.fs.path.delimiter);
    var count: u32 = 0;
    while (folders.next()) |folder| : (count += 1) {
        if (count >= PATH_DIRS_MAX) break;
        const candidate = try std.fs.path.join(arena, &.{ folder, program });
        if (is_file(io, candidate)) return candidate;
    }
    return null;
}

fn is_file(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

const testing = std.testing;

test "lsp config: a server from the table, a shared server id, and the reasons for none" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const table = try languages.merge(arena, &.{});
    // A full entry: command, markers and init options.
    const odin = (try of_path(arena, &table, "src/main.odin")).config;
    try testing.expectEqualStrings("ols", odin.server);
    try testing.expectEqualStrings("ols", odin.command[0]);
    try testing.expectEqualStrings("ols.json", odin.markers[0]);
    try testing.expect(std.mem.find(u8, odin.init_json, "enable_hover") != null);
    // An entry that only names its server takes the command of the entry that describes it.
    const tsx = (try of_path(arena, &table, "a/view.TSX")).config;
    try testing.expectEqualStrings("typescript", tsx.server);
    try testing.expectEqualStrings("typescript-language-server", tsx.command[0]);
    // lsp_id is the language the server gets.
    try testing.expectEqualStrings("c", (try of_path(arena, &table, "x.h")).config.language);
    // Without lsp_id, the server gets the entry id.
    try testing.expectEqualStrings("odin", odin.language);
    // No lsp entry, and no language at all.
    try testing.expect(std.mem.find(
        u8,
        (try of_path(arena, &table, "build.zig")).missing,
        "no language server for zig",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try of_path(arena, &table, "notes.qqq")).missing,
        "no language in the language table",
    ) != null);
    // A server entry may set its own diagnostics waits.
    const waits = try languages.merge(arena, &.{
        \\[{"id":"odin","lsp":{"id":"ols","command":["ols"],"push_grace_ms":1500,"pull_grace_ms":2500}}]
    });
    const ols = (try of_path(arena, &waits, "a.odin")).config;
    try testing.expectEqual(@as(u32, 1500), ols.push_grace_ms);
    try testing.expectEqual(@as(u32, 2500), ols.pull_grace_ms);
}

test "lsp config: a program is found by path and on PATH, a missing one is null" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try testing.expectEqualStrings(
        "/bin/sh",
        (try find_program(arena, testing.io, "", "/bin/sh")).?,
    );
    try testing.expectEqualStrings(
        "/bin/sh",
        (try find_program(arena, testing.io, "/nowhere:/bin", "sh")).?,
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try find_program(arena, testing.io, "/bin:/usr/bin", "ymir-no-such-program"),
    );
}
