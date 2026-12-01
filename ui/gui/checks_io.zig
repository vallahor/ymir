//! Local disk I/O for Settings -> Code checks: loads ~/.ymir/checks.json and
//! <project>/.ymir/checks.json, checks whether each tool is on PATH, and writes toggle edits
//! back to the user checks.json file while preserving unrelated keys and entries.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

const FILE_BYTES_MAX: usize = 256 * 1024;
pub const PATH_BYTES_MAX: usize = 512;

pub const Kind = enum(u8) {
    checks,
    servers,

    pub fn wire_key(kind: Kind) []const u8 {
        return switch (kind) {
            .checks => "checks",
            .servers => "servers",
        };
    }
};

pub const FlagKey = enum(u8) {
    enabled,
    format_on,

    pub fn wire_key(key: FlagKey) []const u8 {
        return switch (key) {
            .enabled => "enabled",
            .format_on => "format_on",
        };
    }
};

/// Handle pending load or toggle requests from Settings -> Code checks.
/// Returns true when UI state changed and needs another frame.
pub fn perform(
    app: *@import("ymir_app").App,
    io: Io,
    arena: Allocator,
    environ: *const std.process.Environ.Map,
) bool {
    var user_buf: [PATH_BYTES_MAX]u8 = undefined;
    const ufile = user_file(&user_buf, environ);
    const project_root = app.project_root();
    var proj_buf: [PATH_BYTES_MAX]u8 = undefined;
    const pfile = project_file(&proj_buf, project_root);

    var changed = false;

    if (app.code_checks.take_pending_toggle()) |toggle| {
        const io_kind: Kind = switch (toggle.kind) {
            .checks => .checks,
            .servers => .servers,
        };
        const io_key: FlagKey = switch (toggle.key) {
            .enabled => .enabled,
            .format_on => .format_on,
        };
        const write_err = set_flag(
            io,
            arena,
            ufile,
            io_kind,
            toggle.id(),
            io_key,
            toggle.value,
        );
        // src/gui/app_settings_checks.odin:22: a failed save is set_err, an error toast.
        if (write_err) |err_msg| {
            var buffer: [@import("ymir_app").CodeChecks.ERROR_BYTES_MAX]u8 = undefined;
            const text = @import("ymir_app").CodeChecks.failed_text(&buffer, ufile, err_msg);
            app.toasts.push_error(text, app.toasts.live_ms orelse 0);
        }
        app.code_checks.load_requested = true;
        changed = true;
    }

    const project_changed = app.code_checks.loaded and
        !std.mem.eql(u8, app.code_checks.last_project(), project_root);
    if (app.code_checks.take_load_request() or project_changed) {
        load_from_paths(io, app.gpa, arena, environ, &app.code_checks, ufile, pfile, project_root);
        changed = true;
    }

    return changed;
}

/// Resolve the user's checks.json path (`YMIR_CHECKS_FILE`, else `$HOME/.ymir/checks.json`).
pub fn user_file(
    buf: *[PATH_BYTES_MAX]u8,
    environ: *const std.process.Environ.Map,
) []const u8 {
    if (environ.get("YMIR_CHECKS_FILE")) |override| {
        if (override.len > 0) {
            const n = @min(override.len, buf.len);
            @memcpy(buf[0..n], override[0..n]);
            return buf[0..n];
        }
    }
    if (environ.get("HOME")) |home| {
        if (home.len > 0) {
            return std.mem.print(buf, "{s}/.ymir/checks.json", .{home}) catch "~/.ymir/checks.json";
        }
    }
    return "~/.ymir/checks.json";
}

/// Resolve the project's checks.json path.
pub fn project_file(buf: *[PATH_BYTES_MAX]u8, project_root: []const u8) []const u8 {
    if (project_root.len == 0) return ".ymir/checks.json";
    return std.mem.print(buf, "{s}/.ymir/checks.json", .{project_root}) catch ".ymir/checks.json";
}

/// Load defaults + user + project checks.json and refresh tool availability on PATH.
pub fn load_from_paths(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    checks: *@import("ymir_app").CodeChecks,
    ufile: []const u8,
    pfile: []const u8,
    project_root: []const u8,
) void {
    const user_text = read_optional(io, arena, ufile);
    const proj_text = if (project_root.len > 0) read_optional(io, arena, pfile) else null;
    checks.load_from_texts(gpa, user_text, proj_text) catch return;
    checks.set_paths(ufile, pfile);
    checks.set_last_project(project_root);

    const path_env = environ.get("PATH") orelse "";
    for (checks.checks) |*ch| {
        ch.found = if (ch.run.len > 0) program_found(io, path_env, ch.run[0]) else true;
    }
    for (checks.servers) |*srv| {
        srv.found = if (srv.command.len > 0) program_found(io, path_env, srv.command[0]) else true;
    }
}

/// Update one boolean flag in `file_path` (`checks` or `servers` array entry matching `id`),
/// preserving all other keys and entries. Returns a short error description on failure, or null.
pub fn set_flag(
    io: Io,
    arena: Allocator,
    file_path: []const u8,
    kind: Kind,
    id: []const u8,
    key: FlagKey,
    value: bool,
) ?[]const u8 {
    var root: std.json.ObjectMap = .empty;
    if (Dir.cwd().readFileAlloc(io, file_path, arena, .limited(FILE_BYTES_MAX))) |data| {
        const parsed = std.json.parseFromSlice(std.json.Value, arena, data, .{}) catch |err| {
            return std.fmt.allocPrint(arena, "not valid JSON ({t})", .{err}) catch "not valid JSON";
        };
        if (parsed.value == .object) {
            root = parsed.value.object;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return std.fmt.allocPrint(arena, "{t}", .{err}) catch "read failed",
    }

    const kind_key = kind.wire_key();
    var arr: std.json.Array = if (root.get(kind_key)) |existing|
        if (existing == .array) existing.array else std.json.Array.init(arena)
    else
        std.json.Array.init(arena);

    var found_idx: ?usize = null;
    for (arr.items, 0..) |item, idx| {
        if (item != .object) continue;
        if (item.object.get("id")) |id_val| {
            if (id_val == .string and std.mem.eql(u8, id_val.string, id)) {
                found_idx = idx;
                break;
            }
        }
    }

    if (found_idx) |idx| {
        var obj = arr.items[idx].object;
        obj.put(arena, key.wire_key(), .{ .bool = value }) catch return "out of memory";
        arr.items[idx] = .{ .object = obj };
    } else {
        var obj: std.json.ObjectMap = .empty;
        const id_copy = arena.dupe(u8, id) catch return "out of memory";
        obj.put(arena, "id", .{ .string = id_copy }) catch return "out of memory";
        obj.put(arena, key.wire_key(), .{ .bool = value }) catch return "out of memory";
        arr.append(.{ .object = obj }) catch return "out of memory";
    }

    root.put(arena, kind_key, .{ .array = arr }) catch return "out of memory";

    const out = std.json.Stringify.valueAlloc(
        arena,
        std.json.Value{ .object = root },
        .{ .whitespace = .indent_2 },
    ) catch return "encode failed";

    if (std.fs.path.dirname(file_path)) |parent| {
        if (parent.len > 0) {
            Dir.cwd().createDirPath(io, parent) catch |err| {
                return std.fmt.allocPrint(arena, "{t}", .{err}) catch "cannot create directory";
            };
        }
    }

    Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = out }) catch |err| {
        return std.fmt.allocPrint(arena, "{t}", .{err}) catch "write failed";
    };
    return null;
}

/// True when `program` exists as a path or on `path_env`.
pub fn program_found(io: Io, path_env: []const u8, program: []const u8) bool {
    if (program.len == 0) return false;
    if (std.mem.findScalar(u8, program, '/') != null or
        std.mem.findScalar(u8, program, '\\') != null)
    {
        _ = Dir.cwd().statFile(io, program, .{}) catch return false;
        return true;
    }
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.mem.print(&path_buf, "{s}/{s}", .{ dir, program }) catch continue;
        const stat = Dir.cwd().statFile(io, full, .{}) catch continue;
        if (stat.kind == .file or stat.kind == .sym_link) return true;
    }
    return false;
}

fn read_optional(io: Io, arena: Allocator, file_path: []const u8) ?[]const u8 {
    if (file_path.len == 0) return null;
    return Dir.cwd().readFileAlloc(io, file_path, arena, .limited(FILE_BYTES_MAX)) catch null;
}

const testing = std.testing;

// reference: src/gui/app_settings_checks.odin:21 (page_checks.flag);
// src/checks/config.odin:270 (set_flag)
test "settings checks_io: set_flag preserves unrelated keys and reports invalid JSON" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const checks_path = try std.fs.path.join(arena, &.{ root, "checks.json" });

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "checks.json",
        .data = "{\"gate\":[\"make\"]," ++
            "\"checks\":[{\"id\":\"odin\",\"enabled\":true,\"format_on\":false}]}",
    });

    try testing.expectEqual(@as(?[]const u8, null), set_flag(
        testing.io,
        arena,
        checks_path,
        .checks,
        "odin",
        .format_on,
        true,
    ));
    try testing.expectEqual(@as(?[]const u8, null), set_flag(
        testing.io,
        arena,
        checks_path,
        .servers,
        "ols",
        .enabled,
        false,
    ));

    const updated = try tmp.dir.readFileAlloc(
        testing.io,
        "checks.json",
        arena,
        .limited(FILE_BYTES_MAX),
    );
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, updated, .{});
    const obj = parsed.value.object;
    // Unrelated top-level key preserved
    try testing.expect(obj.get("gate") != null);
    // Checker entry updated in place, keeping enabled=true
    const checks_arr = obj.get("checks").?.array.items;
    try testing.expectEqual(@as(usize, 1), checks_arr.len);
    try testing.expectEqual(true, checks_arr[0].object.get("enabled").?.bool);
    try testing.expectEqual(true, checks_arr[0].object.get("format_on").?.bool);
    // Server entry added with enabled=false
    const srv_arr = obj.get("servers").?.array.items;
    try testing.expectEqual(@as(usize, 1), srv_arr.len);
    try testing.expectEqualStrings("ols", srv_arr[0].object.get("id").?.string);
    try testing.expectEqual(false, srv_arr[0].object.get("enabled").?.bool);

    // Invalid JSON produces an error instead of overwriting
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "checks.json", .data = "{bad json" });
    const err_msg = set_flag(testing.io, arena, checks_path, .checks, "odin", .enabled, false);
    try testing.expect(err_msg != null);
}

// reference: src/gui/app_settings_checks.odin:22 (page_checks.flag: set_err with ck_failed);
// src/gui/main.odin:1090 (set_err: an error toast); text: src/i18n/i18n.odin:2099
test "settings checks_io: a failed save is an error toast, not a page label" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const checks_path = try std.fs.path.join(arena, &.{ root, "checks.json" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "checks.json", .data = "{bad json" });
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("YMIR_CHECKS_FILE", checks_path);
    try environ.put("PATH", "");
    var app: @import("ymir_app").App = .init(gpa);
    defer app.deinit();
    var pending: @import("ymir_app").CodeChecks.PendingToggle = .{
        .kind = .checks,
        .key = .enabled,
        .value = false,
    };
    @memcpy(pending.id_bytes[0..4], "odin");
    pending.id_len = 4;
    app.code_checks.pending_toggle = pending;
    try testing.expect(perform(&app, testing.io, arena, &environ));
    try testing.expectEqual(1, app.toasts.history_count);
    const want = try std.mem.concat(arena, u8, &.{
        "Could not save ", checks_path, ": not valid JSON (",
    });
    try testing.expect(std.mem.startsWith(u8, app.toasts.history[0].text(), want));
}
