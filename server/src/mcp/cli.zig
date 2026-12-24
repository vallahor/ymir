//! `ymir-server mcp ACTION [ID [JSON]] [--project ROOT]`: the user's MCP server controls for
//! one working tree. The rows go to `<state>/mcp.db` (`config.zig`), the store the session
//! runner reads. Install stores the config only; trust and enable are separate explicit
//! controls; configure revokes trust and disables. Each action but a refused one prints the
//! servers of the tree (`config.inspect`).
const std = @import("std");
const builtin = @import("builtin");
const Writer = std.Io.Writer;
const paths = @import("../platform/paths.zig");
const project_module = @import("../platform/project.zig");
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const private = @import("../store/private.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const Servers = @import("servers.zig");

pub const USAGE =
    \\usage: ymir mcp install|configure|edit ID JSON [--project ROOT]
    \\       ymir mcp trust|enable|disable ID [--project ROOT]
    \\       ymir mcp inspect|reload [--project ROOT]
    \\Install stores configuration only. Trust and enable are separate explicit controls.
    \\Configure and edit revoke trust and disable the server. Environment and header values are
    \\source environment variable names, not credentials. Reload runs in this foreground
    \\process only; use the session RPC to reload a running agent at an idle boundary.
    \\
;

pub const Action = enum { inspect, install, configure, edit, trust, enable, disable, reload };
const HelpFlag = enum { @"--help", @"-h" };
const Flag = enum { @"--project" };
/// The most positional arguments after the action: `ID JSON`.
const POSITIONAL_MAX = 2;

pub const Request = struct {
    action: Action,
    project: []const u8 = ".",
    id: []const u8 = "",
    input: []const u8 = "",
};

pub const Parsed = union(enum) { help, request: Request };

/// The command line after `mcp`; null on a usage error.
pub fn parse(args: []const []const u8) ?Parsed {
    if (args.len == 0) return null;
    if (args.len == 1 and std.meta.stringToEnum(HelpFlag, args[0]) != null) return .help;
    var request: Request = .{ .action = std.meta.stringToEnum(Action, args[0]) orelse return null };
    var positional: [POSITIONAL_MAX][]const u8 = undefined;
    var count: usize = 0;
    var project = false;
    var at: usize = 1;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.meta.stringToEnum(Flag, arg) != null) {
            if (project or at + 1 == args.len or args[at + 1].len == 0) return null;
            at += 1;
            request.project = args[at];
            project = true;
        } else {
            if (arg.len == 0 or arg[0] == '-' or count == POSITIONAL_MAX) return null;
            positional[count] = arg;
            count += 1;
        }
    }
    const wanted: usize = switch (request.action) {
        .inspect, .reload => 0,
        .trust, .enable, .disable => 1,
        .install, .configure, .edit => 2,
    };
    if (count != wanted) return null;
    if (count > 0) request.id = positional[0];
    if (count > 1) request.input = positional[1];
    return .{ .request = request };
}

/// Why the tree or the store cannot be used.
const PlaceError = error{
    RootUnavailable,
    HomeUnavailable,
    HomeUnsafe,
    FolderLink,
    FolderUnsafe,
    FolderCreate,
    DatabaseUnsafe,
    DatabaseOpen,
};

const Refused = PlaceError || config.WriteError;

fn refusal_text(err: Refused) []const u8 {
    return switch (err) {
        error.RootUnavailable => "MCP project root is unavailable",
        error.HomeUnavailable => "MCP HOME is unavailable",
        error.HomeUnsafe => "MCP HOME ownership or permissions are unsafe",
        error.FolderLink => "MCP user directory must not be a symlink",
        error.FolderUnsafe => "MCP user directory ownership or permissions are unsafe",
        error.FolderCreate => "MCP user directory cannot be created",
        error.DatabaseUnsafe => "MCP user database ownership, permissions or path are unsafe",
        error.DatabaseOpen => "MCP user database cannot be opened",
        else => |write| config.refusal_text(write),
    };
}

/// The working tree's key and the store's folder and file.
const Place = struct { root: []const u8, folder: []const u8, file: [:0]const u8 };

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn place_of(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    project: []const u8,
) (PlaceError || error{OutOfMemory})!Place {
    const root = project_module.tree_root(arena, io, project) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoTreeRoot => return error.RootUnavailable,
    };
    const home = environ.get("HOME") orelse "";
    if (!std.fs.path.isAbsolute(home)) return error.HomeUnavailable;
    var home_dir = std.Io.Dir.cwd().openDir(io, home, .{}) catch return error.HomeUnavailable;
    home_dir.close(io);
    const home_real = paths.real_path(arena, io, home) catch return error.HomeUnavailable;
    if (!private.safe_folder(try arena.dupeSentinel(u8, home_real, 0))) return error.HomeUnsafe;
    const current = paths.real_path(arena, io, ".") catch return error.RootUnavailable;
    const folders = paths.native_folders(arena, environ) catch return error.HomeUnavailable;
    const layout = paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(null, environ),
        current,
    ) catch return error.HomeUnavailable;
    const folder = layout.root;
    if (exists(io, folder)) {
        const real = paths.real_path(arena, io, folder) catch return error.FolderLink;
        if (!std.mem.eql(u8, real, folder)) return error.FolderLink;
        if (!private.safe_folder(try arena.dupeSentinel(u8, folder, 0)))
            return error.FolderUnsafe;
    }
    const file = layout.file(arena, .native, config.STORE_FILE) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HomeUnavailable,
    };
    return .{ .root = root, .folder = folder, .file = try arena.dupeSentinel(u8, file, 0) };
}

const Open = enum { read, write };

/// Opens the store after the owner checks of its file, its side files and its folder. A read
/// of a missing store is null and makes nothing.
fn open_store(
    arena: std.mem.Allocator,
    io: std.Io,
    place: Place,
    open: Open,
) (PlaceError || error{OutOfMemory})!?sqlite.Db {
    for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
        const path = try std.mem.concat(arena, u8, &.{ place.file, suffix });
        if (!exists(io, path)) continue;
        const real = paths.real_path(arena, io, path) catch return error.DatabaseUnsafe;
        if (!std.mem.eql(u8, real, path)) return error.DatabaseUnsafe;
        if (!private.safe_consent_file(try arena.dupeSentinel(u8, path, 0)))
            return error.DatabaseUnsafe;
    }
    var refusal: store.Refusal = .{};
    switch (open) {
        .read => {
            if (!exists(io, place.file)) return null;
            return store.open(.mcp, place.file, .read_only, &refusal) catch
                error.DatabaseOpen;
        },
        .write => {
            const permissions: std.Io.File.Permissions = .fromMode(0o700);
            _ = std.Io.Dir.cwd().createDirPathStatus(io, place.folder, permissions) catch
                return error.FolderCreate;
            if (!private.safe_folder(try arena.dupeSentinel(u8, place.folder, 0)))
                return error.FolderUnsafe;
            return config.open_store(place.file, &refusal) catch |err| switch (err) {
                error.Unsafe => error.DatabaseUnsafe,
                else => error.DatabaseOpen,
            };
        },
    }
}

fn apply(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    request: Request,
    action: config.Change,
) (Refused || error{OutOfMemory})!void {
    if (!config.valid_id(request.id)) return error.IdInvalid;
    const encoded = switch (action) {
        .install, .configure => try config.encode_input(arena, request.input),
        .trust, .enable, .disable => "",
    };
    const place = try place_of(arena, io, environ, request.project);
    var db = (try open_store(arena, io, place, .write)).?;
    defer db.close();
    try config.change(db, place.root, request.id, action, encoded);
}

fn apply_edit(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    request: Request,
) (Refused || error{OutOfMemory})!void {
    if (!config.valid_id(request.id)) return error.IdInvalid;
    const place = try place_of(arena, io, environ, request.project);
    var db = (try open_store(arena, io, place, .write)).?;
    defer db.close();
    try config.edit(arena, db, place.root, request.id, request.input);
}

/// Starts each trusted and enabled server once, as a session would, and stops it.
fn reload(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    project: []const u8,
    err: *Writer,
) (Refused || Writer.Error || error{OutOfMemory})!bool {
    const place = try place_of(arena, io, environ, project);
    var db = (try open_store(arena, io, place, .read)) orelse return true;
    defer db.close();
    const rows = config.load_enabled(arena, db, place.root) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DatabaseOpen,
    };
    if (rows.len == 0) return true;
    const names = environ.keys();
    const entries = try arena.alloc([]const u8, names.len);
    for (names, entries) |name, *entry| {
        entry.* = try arena.print("{s}={s}", .{ name, environ.get(name).? });
    }
    var configs: [config.CONFIGS_MAX]config.Server = undefined;
    for (rows, configs[0..rows.len]) |row, *server| {
        server.* = config.parse(arena, row.id, row.config, entries) catch |failure| {
            try err.print("mcp: server validation failed: {s}\n", .{
                protocol.error_text(failure),
            });
            return false;
        };
    }
    var system_clock: SystemClock = .init(io);
    var stop: std.atomic.Value(bool) = .init(false);
    const servers = try arena.create(Servers);
    try servers.start(
        gpa,
        io,
        system_clock.clock(),
        configs[0..rows.len],
        null,
        .{},
        Servers.STARTUP_TIMEOUT_MS,
        &stop,
    );
    defer servers.deinit();
    if (servers.failure()) |failed| {
        try err.print("mcp: server validation failed: {s}\n", .{failure_name(failed.why)});
        return false;
    }
    return true;
}

/// The client error name for a start failure: the reload line names the error, not its text.
/// A stdio server that does not start is a transport failure.
fn failure_name(why: []const u8) []const u8 {
    if (std.mem.startsWith(u8, why, "the MCP server did not start")) return "Transport";
    inline for (@typeInfo(protocol.Error).error_set.error_names.?) |name| {
        const failure = @field(protocol.Error, name);
        if (std.mem.eql(u8, why, protocol.error_text(failure))) return name;
    }
    return "Transport";
}

pub const RunError = Writer.Error || error{OutOfMemory};

/// Exit 0 when done, 1 when refused, 2 on a usage error.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
) RunError!u8 {
    return execute(init.arena.allocator(), init.gpa, init.io, init.environ_map, args, out, err);
}

fn execute(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
) RunError!u8 {
    const parsed = parse(args) orelse {
        try err.writeAll(USAGE);
        return 2;
    };
    const request = switch (parsed) {
        .help => {
            try out.writeAll(USAGE);
            return 0;
        },
        .request => |request| request,
    };
    if (comptime builtin.os.tag == .windows) {
        try err.writeAll("mcp: MCP is not supported on Windows\n");
        return 1;
    }
    if (request.action == .edit) {
        apply_edit(arena, io, environ, request) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |refused| return refuse(err, refused),
        };
    } else {
        const action: ?config.Change = switch (request.action) {
            .inspect, .reload, .edit => null,
            .install => .install,
            .configure => .configure,
            .trust => .trust,
            .enable => .enable,
            .disable => .disable,
        };
        if (action) |change| {
            apply(arena, io, environ, request, change) catch |failure| switch (failure) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |refused| return refuse(err, refused),
            };
        }
    }
    if (request.action == .reload) {
        const ready = reload(arena, gpa, io, environ, request.project, err) catch |failure|
            switch (failure) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => return error.WriteFailed,
                else => |refused| return refuse(err, refused),
            };
        if (!ready) return 1;
    }
    const listing = list_servers(arena, io, environ, request.project) catch |failure|
        switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |refused| return refuse(err, refused),
        };
    try out.print("{s}\n", .{listing});
    return 0;
}

fn list_servers(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    project: []const u8,
) (Refused || error{OutOfMemory})![]const u8 {
    const place = try place_of(arena, io, environ, project);
    var db = (try open_store(arena, io, place, .read)) orelse return "[]";
    defer db.close();
    return config.inspect(arena, db, place.root);
}

fn refuse(err: *Writer, refused: Refused) Writer.Error!u8 {
    try err.print("mcp: {s}\n", .{refusal_text(refused)});
    return 1;
}

const testing = std.testing;

const Outcome = struct { code: u8, out: []const u8, err: []const u8 };

fn call(
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
) !Outcome {
    var out: Writer.Allocating = .init(arena);
    var err: Writer.Allocating = .init(arena);
    const gpa = testing.allocator;
    const code = try execute(arena, gpa, testing.io, environ, args, &out.writer, &err.writer);
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

/// What the session runner starts for `root`, read as the runner reads it.
fn enabled_rows(arena: std.mem.Allocator, file: [:0]const u8, root: []const u8) ![]config.Row {
    var refusal: store.Refusal = .{};
    var db = try config.open_store(file, &refusal);
    defer db.close();
    return config.load_enabled(arena, db, root);
}

fn expect_outcome(expected: Outcome, actual: Outcome) !void {
    try testing.expectEqualStrings(expected.out, actual.out);
    try testing.expectEqualStrings(expected.err, actual.err);
    try testing.expectEqual(expected.code, actual.code);
}

test "mcp cli: the arguments parse as the documented forms" {
    const install = parse(&.{ "install", "demo", "{}", "--project", "/tmp/project" }).?.request;
    try testing.expectEqual(Action.install, install.action);
    try testing.expectEqualStrings("demo", install.id);
    try testing.expectEqualStrings("{}", install.input);
    try testing.expectEqualStrings("/tmp/project", install.project);
    for ([_][]const u8{ "trust", "enable", "disable" }) |action|
        try testing.expect(parse(&.{ action, "demo" }) != null);
    for ([_][]const u8{ "inspect", "reload" }) |action| {
        const request = parse(&.{action}).?.request;
        try testing.expectEqualStrings(".", request.project);
    }
    try testing.expect(parse(&.{ "configure", "demo", "{}" }) != null);
    try testing.expect(parse(&.{"--help"}).? == .help);
    try testing.expect(parse(&.{"-h"}).? == .help);
    for ([_][]const []const u8{
        &.{},
        &.{"unknown"},
        &.{ "install", "demo" },
        &.{ "configure", "demo" },
        &.{"enable"},
        &.{ "inspect", "demo" },
        &.{ "reload", "--project" },
        &.{ "inspect", "--project", "a", "--project", "b" },
        &.{ "inspect", "--project", "" },
        &.{ "enable", "demo", "--yes" },
        &.{ "trust", "demo", "other" },
        &.{ "trust", "" },
        &.{ "--help", "inspect" },
    }) |args| try testing.expect(parse(args) == null);
}

// reference: src/mcp_control/config_test.odin:13
test "mcp cli: each action writes its row and the session loader reads it" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "home");
    try tmp.dir.createDirPath(testing.io, "proj");
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    const base = buffer[0..length];
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const state = try std.fs.path.join(arena, &.{ home, ".ymir" });
    const project = try std.fs.path.join(arena, &.{ base, "proj" });
    const file = try std.mem.concatWithSentinel(arena, u8, &.{ state, "/mcp.db" }, 0);
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", home);
    try environ.put(paths.STATE_ENV, state);
    const root = try project_module.tree_root(arena, testing.io, project);
    const stdio_input =
        \\{"transport":"stdio","command":"/usr/bin/env","args":["x"],"env":{"HOME":"HOME"}}
    ;
    const stdio_stored = "{\"transport\":\"stdio\",\"command\":\"/usr/bin/env\"," ++
        "\"args\":[\"x\"],\"env\":{\"HOME\":\"HOME\"},\"url\":\"\",\"headers\":{}}";
    const http_input = "{\"transport\":\"http\",\"url\":\"https://mcp.example/x\"}";
    const http_stored = "{\"transport\":\"http\",\"command\":\"\",\"args\":[],\"env\":{}," ++
        "\"url\":\"https://mcp.example/x\",\"headers\":{}}";
    const none = "[{\"id\":\"time\",\"trusted\":false,\"enabled\":false}]\n";
    const trusted = "[{\"id\":\"time\",\"trusted\":true,\"enabled\":false}]\n";
    const both = "[{\"id\":\"time\",\"trusted\":true,\"enabled\":true}]\n";
    const flag = "--project";

    // No store yet: inspect lists nothing and makes no file.
    try expect_outcome(.{ .code = 0, .out = "[]\n", .err = "" }, try call(arena, &environ, &.{
        "inspect", flag, project,
    }));
    try testing.expect(!exists(testing.io, file));
    // Install stores the config only: neither trusted nor enabled, so nothing starts.
    try expect_outcome(.{ .code = 0, .out = none, .err = "" }, try call(arena, &environ, &.{
        "install", "time", stdio_input, flag, project,
    }));
    try testing.expectEqual(0, (try enabled_rows(arena, file, root)).len);
    // Enable needs trust first.
    try expect_outcome(.{
        .code = 1,
        .out = "",
        .err = "mcp: MCP requires explicit trust of the current configuration\n",
    }, try call(arena, &environ, &.{ "enable", "time", flag, project }));
    try expect_outcome(.{ .code = 0, .out = trusted, .err = "" }, try call(arena, &environ, &.{
        "trust", "time", flag, project,
    }));
    try testing.expectEqual(0, (try enabled_rows(arena, file, root)).len);
    try expect_outcome(.{ .code = 0, .out = both, .err = "" }, try call(arena, &environ, &.{
        "enable", "time", flag, project,
    }));
    const started = try enabled_rows(arena, file, root);
    try testing.expectEqual(1, started.len);
    try testing.expectEqualStrings("time", started[0].id);
    try testing.expectEqualStrings(stdio_stored, started[0].config);
    try expect_outcome(.{ .code = 0, .out = trusted, .err = "" }, try call(arena, &environ, &.{
        "disable", "time", flag, project,
    }));
    try testing.expectEqual(0, (try enabled_rows(arena, file, root)).len);
    // Configure revokes trust and disables; the new config starts after trust and enable.
    _ = try call(arena, &environ, &.{ "enable", "time", flag, project });
    try expect_outcome(.{ .code = 0, .out = none, .err = "" }, try call(arena, &environ, &.{
        "configure", "time", http_input, flag, project,
    }));
    try testing.expectEqual(0, (try enabled_rows(arena, file, root)).len);
    _ = try call(arena, &environ, &.{ "trust", "time", flag, project });
    _ = try call(arena, &environ, &.{ "enable", "time", flag, project });
    const reconfigured = try enabled_rows(arena, file, root);
    try testing.expectEqual(1, reconfigured.len);
    try testing.expectEqualStrings(http_stored, reconfigured[0].config);
    // Each refusal: exit 1, its text on stderr, nothing on stdout, no row changed.
    for ([_]struct { args: []const []const u8, why: []const u8 }{
        .{
            .args = &.{ "install", "time", stdio_input, flag, project },
            .why = "MCP configuration already exists; use configure",
        },
        .{
            .args = &.{ "trust", "other", flag, project },
            .why = "MCP configuration is not installed for this working tree",
        },
        .{
            .args = &.{ "configure", "other", stdio_input, flag, project },
            .why = "MCP configuration is not installed for this working tree",
        },
        .{
            .args = &.{ "install", "bad/id", stdio_input, flag, project },
            .why = "MCP ID is invalid",
        },
        .{
            .args = &.{ "install", "web", "not json", flag, project },
            .why = "MCP configuration must match the documented JSON object",
        },
        .{
            .args = &.{ "install", "web", stdio_input, flag, "/no/such/folder" },
            .why = "MCP project root is unavailable",
        },
    }) |case| {
        const why = try std.mem.concat(arena, u8, &.{ "mcp: ", case.why, "\n" });
        const refused = try call(arena, &environ, case.args);
        try expect_outcome(.{ .code = 1, .out = "", .err = why }, refused);
    }
    try testing.expectEqual(1, (try enabled_rows(arena, file, root)).len);
    // A usage error: exit 2 and the usage on stderr; help: exit 0 and the usage on stdout.
    const usage: Outcome = .{ .code = 2, .out = "", .err = USAGE };
    try expect_outcome(usage, try call(arena, &environ, &.{"bogus"}));
    try expect_outcome(usage, try call(arena, &environ, &.{"enable"}));
    const help: Outcome = .{ .code = 0, .out = USAGE, .err = "" };
    try expect_outcome(help, try call(arena, &environ, &.{"--help"}));
}

test "mcp cli: edit merges partial JSON in place and revokes trust" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var home_dir = testing.tmpDir(.{});
    defer home_dir.cleanup();
    const home = try home_dir.dir.realPathFileAlloc(testing.io, ".", arena);
    var proj_dir = testing.tmpDir(.{});
    defer proj_dir.cleanup();
    const project = try proj_dir.dir.realPathFileAlloc(testing.io, ".", arena);

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("HOME", home);

    const flag = "--project";
    const initial =
        "{\"transport\":\"http\",\"url\":\"https://example.com/mcp\"," ++
        "\"headers\":{\"Authorization\":\"TOK_1\"}}";
    const r_inst = try call(arena, &environ, &.{ "install", "web", initial, flag, project });
    try testing.expectEqual(@as(u8, 0), r_inst.code);
    const r_tr = try call(arena, &environ, &.{ "trust", "web", flag, project });
    try testing.expectEqual(@as(u8, 0), r_tr.code);
    const r_en = try call(arena, &environ, &.{ "enable", "web", flag, project });
    try testing.expectEqual(@as(u8, 0), r_en.code);

    // Partial edit updates only headers and revokes trust/enabled.
    const edited = try call(arena, &environ, &.{
        "edit",
        "web",
        "{\"headers\":{\"Authorization\":\"TOK_2\"}}",
        flag,
        project,
    });
    try expect_outcome(.{
        .code = 0,
        .out = "[{\"id\":\"web\",\"trusted\":false,\"enabled\":false}]\n",
        .err = "",
    }, edited);

    // Unknown server returns exit 1.
    const unknown = try call(
        arena,
        &environ,
        &.{ "edit", "nope", "{\"url\":\"https://example.com/v2\"}", flag, project },
    );
    try testing.expectEqual(@as(u8, 1), unknown.code);
}
