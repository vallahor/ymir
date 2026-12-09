//! Project workflow discovery and loading from `.ymir/workflows/<name>.lua`.
//!
//! Workflows are executable Lua programs validated with the native Zig Lua 5.4 parser
//! without executing them. Skills remain `.md` files and are refused as workflow names.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Parser = @import("../lua/parser.zig");
const paths = @import("../platform/paths.zig");
const run_module = @import("../subagent/run.zig");
const native = @import("native.zig");

/// Workspace-relative folder that stores saved project workflows.
pub const WORKFLOWS_REL_DIR = ".ymir/workflows";
/// File extension required for saved project workflows.
pub const WORKFLOW_EXT = ".lua";
/// Maximum length in bytes for a workflow name.
pub const NAME_MAX: usize = 64;
/// Maximum number of project workflow entries returned by `list_project_workflows`.
pub const LIST_MAX: usize = 1024;

/// Closed set of reasons why a project workflow load or resolution is refused.
pub const RefusalKind = enum {
    invalid_name,
    markdown_not_workflow,
    path_traversal,
    outside_root,
    symlink_escape,
    not_found,
    empty_file,
    too_large,
    syntax_error,
    io_error,
};

/// A validated project workflow loaded from `.ymir/workflows/<name>.lua`.
pub const LoadedWorkflow = struct {
    name: []u8,
    path: []u8,
    code: []u8,

    pub fn deinit(self: *LoadedWorkflow, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
        gpa.free(self.code);
        self.* = undefined;
    }
};

/// A structured refusal produced during name validation, path containment, or Lua parsing.
pub const Refusal = struct {
    kind: RefusalKind,
    detail: []u8,

    pub fn deinit(self: *Refusal, gpa: Allocator) void {
        gpa.free(self.detail);
        self.* = undefined;
    }
};

/// A validated and confined `.ymir/workflows/<name>.lua` path resolved without reading bytes.
pub const ResolvedProjectPath = struct {
    name: []u8,
    rel_path: []u8,
    real_ws: [:0]u8,
    real_target: [:0]u8,

    pub fn deinit(self: *ResolvedProjectPath, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.rel_path);
        gpa.free(self.real_ws);
        gpa.free(self.real_target);
        self.* = undefined;
    }
};

/// Outcome of resolving and confining a named project workflow path before reading bytes.
pub const ResolvePathResult = union(enum) {
    ok: ResolvedProjectPath,
    not_found,
    refused: Refusal,

    pub fn deinit(self: *ResolvePathResult, gpa: Allocator) void {
        switch (self.*) {
            .ok => |*resolved| resolved.deinit(gpa),
            .not_found => {},
            .refused => |*refusal| refusal.deinit(gpa),
        }
        self.* = .not_found;
    }
};

/// Outcome of loading one named project workflow from `<workspace>/.ymir/workflows/<name>.lua`.
pub const LoadResult = union(enum) {
    ok: LoadedWorkflow,
    not_found,
    refused: Refusal,

    pub fn deinit(self: *LoadResult, gpa: Allocator) void {
        switch (self.*) {
            .ok => |*loaded| loaded.deinit(gpa),
            .not_found => {},
            .refused => |*refusal| refusal.deinit(gpa),
        }
        self.* = .not_found;
    }
};

/// Outcome of resolving a workflow name across saved project workflows and built-in strategies.
pub const ResolvedWorkflow = union(enum) {
    project_lua: LoadedWorkflow,
    native: native.NativeWorkflow,
    not_found,
    refused: Refusal,

    pub fn deinit(self: *ResolvedWorkflow, gpa: Allocator) void {
        switch (self.*) {
            .project_lua => |*loaded| loaded.deinit(gpa),
            .native, .not_found => {},
            .refused => |*refusal| refusal.deinit(gpa),
        }
        self.* = .not_found;
    }
};

/// Validates a workflow name before any filesystem access.
/// Returns `null` when valid, or the closed `RefusalKind` explaining the rejection.
pub fn validate_name(name: []const u8) ?RefusalKind {
    if (name.len == 0 or name.len > NAME_MAX) return .invalid_name;

    for (name) |c| {
        switch (c) {
            '/', '\\', 0 => return .path_traversal,
            else => {},
        }
    }
    if (std.mem.find(u8, name, "..") != null) return .path_traversal;

    if (name.len >= 3 and std.ascii.eqlIgnoreCase(name[name.len - 3 ..], ".md")) {
        return .markdown_not_workflow;
    }

    if (!is_name_start(name[0])) return .invalid_name;
    for (name[1..]) |c| {
        if (!is_name_rest(c)) return .invalid_name;
    }
    return null;
}

/// Validates Lua 5.4 source syntax with the native Zig Lua parser without executing the code.
/// Returns `null` when valid, or an owned syntax diagnostic string when invalid.
pub fn validate_lua_syntax(gpa: Allocator, code: []const u8) error{OutOfMemory}!?[]u8 {
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();

    const msg = try parser.refusal(code, .{ .chunk = "@workflow.lua" }) orelse return null;
    return try gpa.dupe(u8, msg);
}

/// Validates `name` and confines `<workspace>/.ymir/workflows/<name>.lua` inside the workspace
/// without reading file bytes or parsing Lua.
pub fn resolve_project_workflow_path(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    name: []const u8,
) error{OutOfMemory}!ResolvePathResult {
    if (validate_name(name)) |kind| {
        return .{ .refused = .{
            .kind = kind,
            .detail = try name_refusal_detail(gpa, kind, name),
        } };
    }
    if (workspace.len == 0) {
        return .{ .refused = .{
            .kind = .outside_root,
            .detail = try gpa.dupe(u8, "workspace root path is empty"),
        } };
    }

    const cwd = std.Io.Dir.cwd();
    const real_ws = cwd.realPathFileAlloc(io, workspace, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = .{
            .kind = .io_error,
            .detail = try gpa.print("cannot resolve workspace root: {s}", .{@errorName(err)}),
        } },
    };
    errdefer gpa.free(real_ws);

    const workflows_joined = try std.fs.path.join(gpa, &.{ real_ws, WORKFLOWS_REL_DIR });
    defer gpa.free(workflows_joined);

    const real_workflows_dir = cwd.realPathFileAlloc(
        io,
        workflows_joined,
        gpa,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => {
            gpa.free(real_ws);
            return .not_found;
        },
        else => {
            const detail = try gpa.print(
                "cannot resolve workflows folder: {s}",
                .{@errorName(err)},
            );
            gpa.free(real_ws);
            return .{ .refused = .{ .kind = .io_error, .detail = detail } };
        },
    };
    defer gpa.free(real_workflows_dir);

    if (!is_strictly_inside(real_workflows_dir, real_ws)) {
        const detail = try gpa.dupe(u8, "workflows folder resolves outside the workspace root");
        gpa.free(real_ws);
        return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
    }

    const filename = try gpa.print("{s}{s}", .{ name, WORKFLOW_EXT });
    defer gpa.free(filename);

    const joined = try std.fs.path.join(gpa, &.{ real_workflows_dir, filename });
    defer gpa.free(joined);

    // Verify literal joined path through kernel lookup (Darwin realpath guard).
    const st = cwd.statFile(io, joined, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            gpa.free(real_ws);
            return .not_found;
        },
        else => {
            const detail = try gpa.print("cannot stat workflow file: {s}", .{@errorName(err)});
            gpa.free(real_ws);
            return .{ .refused = .{ .kind = .io_error, .detail = detail } };
        },
    };
    if (st.kind != .file) {
        const detail = try gpa.dupe(u8, "workflow path is not a regular file");
        gpa.free(real_ws);
        return .{ .refused = .{ .kind = .io_error, .detail = detail } };
    }

    const real_target = cwd.realPathFileAlloc(io, joined, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {
            gpa.free(real_ws);
            return .not_found;
        },
        else => {
            const detail = try gpa.print("cannot resolve workflow file: {s}", .{@errorName(err)});
            gpa.free(real_ws);
            return .{ .refused = .{ .kind = .io_error, .detail = detail } };
        },
    };
    errdefer gpa.free(real_target);

    if (!is_strictly_inside(real_target, real_workflows_dir)) {
        const detail = try gpa.dupe(u8, "workflow file resolves outside .ymir/workflows");
        gpa.free(real_target);
        gpa.free(real_ws);
        return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
    }
    if (!is_strictly_inside(real_target, real_ws)) {
        const detail = try gpa.dupe(u8, "workflow file resolves outside the workspace root");
        gpa.free(real_target);
        gpa.free(real_ws);
        return .{ .refused = .{ .kind = .outside_root, .detail = detail } };
    }

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);

    const rel_path = try gpa.print("{s}/{s}{s}", .{ WORKFLOWS_REL_DIR, name, WORKFLOW_EXT });
    errdefer gpa.free(rel_path);

    return .{ .ok = .{
        .name = owned_name,
        .rel_path = rel_path,
        .real_ws = real_ws,
        .real_target = real_target,
    } };
}

/// Reads bytes from an already-confined workflow file path and validates size, non-empty content,
/// and Lua 5.4 syntax without executing it.
pub fn read_and_validate_workflow(
    gpa: Allocator,
    io: std.Io,
    target_path: []const u8,
    name: []const u8,
    rel_path: []const u8,
) error{OutOfMemory}!LoadResult {
    const cwd = std.Io.Dir.cwd();
    const code = cwd.readFileAlloc(
        io,
        target_path,
        gpa,
        .limited(run_module.WORKFLOW_CODE_MAX + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return make_refused(
            gpa,
            .too_large,
            try gpa.print(
                "workflow exceeds {d} byte limit",
                .{run_module.WORKFLOW_CODE_MAX},
            ),
        ),
        error.FileNotFound => return .not_found,
        else => return make_refused(
            gpa,
            .io_error,
            try gpa.print("cannot read workflow file: {s}", .{@errorName(err)}),
        ),
    };
    errdefer gpa.free(code);

    if (code.len > run_module.WORKFLOW_CODE_MAX) {
        const detail = try gpa.print(
            "workflow exceeds {d} byte limit",
            .{run_module.WORKFLOW_CODE_MAX},
        );
        gpa.free(code);
        return make_refused(gpa, .too_large, detail);
    }

    if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
        const detail = try gpa.dupe(u8, "workflow file is empty");
        gpa.free(code);
        return make_refused(gpa, .empty_file, detail);
    }

    if (try validate_lua_syntax(gpa, code)) |diag| {
        gpa.free(code);
        return make_refused(gpa, .syntax_error, diag);
    }

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);

    const owned_path = try gpa.dupe(u8, rel_path);
    errdefer gpa.free(owned_path);

    return .{ .ok = .{
        .name = owned_name,
        .path = owned_path,
        .code = code,
    } };
}

/// Loads and validates `<workspace>/.ymir/workflows/<name>.lua`.
/// Validates the name before touching the filesystem and enforces strict symlink containment.
pub fn load_project_workflow(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    name: []const u8,
) error{OutOfMemory}!LoadResult {
    var resolved = try resolve_project_workflow_path(gpa, io, workspace, name);
    switch (resolved) {
        .not_found => return .not_found,
        .refused => |ref| return .{ .refused = ref },
        .ok => |*path_info| {
            defer path_info.deinit(gpa);
            return read_and_validate_workflow(
                gpa,
                io,
                path_info.real_target,
                path_info.name,
                path_info.rel_path,
            );
        },
    }
}

/// Resolves a workflow name: saved project `.lua` workflows override built-in native strategies.
/// Invalid names and malformed/refused project files return `.refused` without silent fallback.
pub fn resolve_workflow(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    name: []const u8,
) error{OutOfMemory}!ResolvedWorkflow {
    if (validate_name(name)) |kind| {
        return .{ .refused = .{
            .kind = kind,
            .detail = try name_refusal_detail(gpa, kind, name),
        } };
    }

    const loaded = try load_project_workflow(gpa, io, workspace, name);
    return switch (loaded) {
        .ok => |wf| .{ .project_lua = wf },
        .refused => |ref| .{ .refused = ref },
        .not_found => if (native.NativeWorkflow.parse(name)) |nw|
            .{ .native = nw }
        else
            .not_found,
    };
}

/// Lists valid `.lua` project workflow names (without `.lua` extension) sorted lexicographically.
/// Ignores `.md` files, invalid names, and entries escaping `.ymir/workflows`.
/// Returns an empty slice when `.ymir/workflows` does not exist.
pub fn list_project_workflows(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
) error{OutOfMemory}![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |item| gpa.free(item);
        names.deinit(gpa);
    }

    if (workspace.len == 0) return names.toOwnedSlice(gpa);

    const cwd = std.Io.Dir.cwd();
    const real_ws = cwd.realPathFileAlloc(io, workspace, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return names.toOwnedSlice(gpa),
    };
    defer gpa.free(real_ws);

    const workflows_joined = try std.fs.path.join(gpa, &.{ real_ws, WORKFLOWS_REL_DIR });
    defer gpa.free(workflows_joined);

    const real_workflows_dir = cwd.realPathFileAlloc(
        io,
        workflows_joined,
        gpa,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return names.toOwnedSlice(gpa),
    };
    defer gpa.free(real_workflows_dir);

    if (!is_strictly_inside(real_workflows_dir, real_ws)) {
        return names.toOwnedSlice(gpa);
    }

    var dir = cwd.openDir(io, real_workflows_dir, .{ .iterate = true }) catch {
        return names.toOwnedSlice(gpa);
    };
    defer dir.close(io);

    var iter = dir.iterate();
    while (names.items.len < LIST_MAX) {
        const maybe_entry = iter.next(io) catch break;
        const entry = maybe_entry orelse break;

        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }

        if (!std.mem.endsWith(u8, entry.name, WORKFLOW_EXT)) continue;
        const stem = entry.name[0 .. entry.name.len - WORKFLOW_EXT.len];
        if (validate_name(stem) != null) continue;

        if (entry.kind == .sym_link) {
            if (!try symlink_entry_contained(gpa, io, real_workflows_dir, entry.name)) {
                continue;
            }
        }

        try names.append(gpa, try gpa.dupe(u8, stem));
    }

    std.mem.sort([]u8, names.items, {}, less_than_bytes);
    return names.toOwnedSlice(gpa);
}

/// Frees a slice of workflow names returned by `list_project_workflows`.
pub fn free_workflow_list(gpa: Allocator, list: [][]u8) void {
    for (list) |item| gpa.free(item);
    gpa.free(list);
}

fn is_name_start(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn is_name_rest(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn is_strictly_inside(path: []const u8, folder: []const u8) bool {
    if (path.len == 0 or folder.len == 0) return false;
    return paths.is_inside(.native, path, folder) and !paths.equal(.native, path, folder);
}

fn make_refused(gpa: Allocator, kind: RefusalKind, detail: []u8) LoadResult {
    _ = gpa;
    assert(detail.len > 0);
    return .{ .refused = .{ .kind = kind, .detail = detail } };
}

fn name_refusal_detail(
    gpa: Allocator,
    kind: RefusalKind,
    name: []const u8,
) error{OutOfMemory}![]u8 {
    return switch (kind) {
        .markdown_not_workflow => gpa.dupe(
            u8,
            "markdown files (.md) are skills, not executable .lua workflows",
        ),
        .path_traversal => gpa.dupe(
            u8,
            "workflow name must not contain path separators, '..', or NUL bytes",
        ),
        .invalid_name => if (name.len == 0)
            gpa.dupe(u8, "workflow name must not be empty")
        else if (name.len > NAME_MAX)
            gpa.print("workflow name exceeds {d} characters", .{NAME_MAX})
        else
            gpa.dupe(
                u8,
                "workflow name must start with [A-Za-z0-9_] and use only [A-Za-z0-9_-]",
            ),
        .outside_root,
        .symlink_escape,
        .not_found,
        .empty_file,
        .too_large,
        .syntax_error,
        .io_error,
        => unreachable,
    };
}

fn symlink_entry_contained(
    gpa: Allocator,
    io: std.Io,
    real_workflows_dir: []const u8,
    entry_name: []const u8,
) error{OutOfMemory}!bool {
    const cwd = std.Io.Dir.cwd();
    const joined = try std.fs.path.join(gpa, &.{ real_workflows_dir, entry_name });
    defer gpa.free(joined);

    const st = cwd.statFile(io, joined, .{}) catch return false;
    if (st.kind != .file) return false;

    const real_target = cwd.realPathFileAlloc(io, joined, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer gpa.free(real_target);

    return is_strictly_inside(real_target, real_workflows_dir);
}

fn less_than_bytes(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const testing = std.testing;

fn create_file(dir: std.Io.Dir, io: std.Io, sub_path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| {
        try dir.createDirPath(io, parent);
    }
    var file = try dir.createFile(io, sub_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

test "project_workflows: validate_name accepts valid names and rejects invalid inputs" {
    try testing.expectEqual(@as(?RefusalKind, null), validate_name("deploy"));
    try testing.expectEqual(@as(?RefusalKind, null), validate_name("release_v2-rc1"));
    try testing.expectEqual(@as(?RefusalKind, null), validate_name("_internal"));
    try testing.expectEqual(@as(?RefusalKind, null), validate_name("123_step"));

    const max_name: [NAME_MAX]u8 = @splat('a');
    try testing.expectEqual(@as(?RefusalKind, null), validate_name(&max_name));

    const over_max: [NAME_MAX + 1]u8 = @splat('a');
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name(&over_max));
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name(""));
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name("-leading-dash"));
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name("has space"));
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name("foo.lua"));
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name("foo.bar"));
    try testing.expectEqual(@as(?RefusalKind, .invalid_name), validate_name("bad\tname"));

    try testing.expectEqual(
        @as(?RefusalKind, .markdown_not_workflow),
        validate_name("skill.md"),
    );
    try testing.expectEqual(
        @as(?RefusalKind, .markdown_not_workflow),
        validate_name("SKILL.MD"),
    );
    try testing.expectEqual(
        @as(?RefusalKind, .markdown_not_workflow),
        validate_name("guide.Md"),
    );

    try testing.expectEqual(@as(?RefusalKind, .path_traversal), validate_name("../evil"));
    try testing.expectEqual(@as(?RefusalKind, .path_traversal), validate_name("a/b"));
    try testing.expectEqual(@as(?RefusalKind, .path_traversal), validate_name("a\\b"));
    try testing.expectEqual(@as(?RefusalKind, .path_traversal), validate_name("a..b"));
    try testing.expectEqual(@as(?RefusalKind, .path_traversal), validate_name("a\x00b"));
    try testing.expectEqual(@as(?RefusalKind, .path_traversal), validate_name("../skill.md"));
}

test "project_workflows: validate_lua_syntax accepts valid Lua and rejects syntax errors" {
    const gpa = testing.allocator;

    const ok = try validate_lua_syntax(gpa, "local x = 1 + 2\nreturn { ok = true, x = x }\n");
    try testing.expect(ok == null);

    const bad = try validate_lua_syntax(gpa, "local x = \n");
    try testing.expect(bad != null);
    defer gpa.free(bad.?);
    try testing.expect(bad.?.len > 0);
    try testing.expect(std.mem.find(u8, bad.?, "workflow.lua") != null);
}

test "project_workflows: load_project_workflow loads valid workflow and reports missing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    // Missing .ymir/workflows folder returns .not_found.
    var missing_dir = try load_project_workflow(gpa, io, ws, "deploy");
    defer missing_dir.deinit(gpa);
    try testing.expectEqual(std.meta.Tag(LoadResult).not_found, std.meta.activeTag(missing_dir));

    const code = "local step = 1\nreturn { status = 'ok', step = step }\n";
    try create_file(tmp.dir, io, ".ymir/workflows/deploy.lua", code);

    var loaded = try load_project_workflow(gpa, io, ws, "deploy");
    defer loaded.deinit(gpa);
    switch (loaded) {
        .ok => |wf| {
            try testing.expectEqualStrings("deploy", wf.name);
            try testing.expectEqualStrings(".ymir/workflows/deploy.lua", wf.path);
            try testing.expectEqualStrings(code, wf.code);
        },
        else => return error.TestUnexpectedResult,
    }

    // Missing file inside existing folder returns .not_found.
    var missing_file = try load_project_workflow(gpa, io, ws, "other");
    defer missing_file.deinit(gpa);
    try testing.expectEqual(std.meta.Tag(LoadResult).not_found, std.meta.activeTag(missing_file));
}

test "project_workflows: load_project_workflow refuses empty, too_large, and syntax_error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    try create_file(tmp.dir, io, ".ymir/workflows/empty.lua", "   \n\t\r\n");
    var res_empty = try load_project_workflow(gpa, io, ws, "empty");
    defer res_empty.deinit(gpa);
    switch (res_empty) {
        .refused => |ref| try testing.expectEqual(RefusalKind.empty_file, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    try create_file(tmp.dir, io, ".ymir/workflows/broken.lua", "if true then");
    var res_syntax = try load_project_workflow(gpa, io, ws, "broken");
    defer res_syntax.deinit(gpa);
    switch (res_syntax) {
        .refused => |ref| {
            try testing.expectEqual(RefusalKind.syntax_error, ref.kind);
            try testing.expect(ref.detail.len > 0);
        },
        else => return error.TestUnexpectedResult,
    }

    const oversized = try gpa.alloc(u8, run_module.WORKFLOW_CODE_MAX + 1);
    defer gpa.free(oversized);
    @memset(oversized, 'a');
    try create_file(tmp.dir, io, ".ymir/workflows/huge.lua", oversized);
    var res_huge = try load_project_workflow(gpa, io, ws, "huge");
    defer res_huge.deinit(gpa);
    switch (res_huge) {
        .refused => |ref| try testing.expectEqual(RefusalKind.too_large, ref.kind),
        else => return error.TestUnexpectedResult,
    }
}

test "project_workflows: load_project_workflow refuses symlink escape on file and folder" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try create_file(tmp.dir, io, "outside.lua", "return 42\n");

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const outside_file = try tmp.dir.realPathFileAlloc(io, "outside.lua", gpa);
    defer gpa.free(outside_file);

    try tmp.dir.symLink(io, outside_file, "ws/.ymir/workflows/escape.lua", .{});
    var file_escape = try load_project_workflow(gpa, io, ws, "escape");
    defer file_escape.deinit(gpa);
    switch (file_escape) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Symlinked .ymir/workflows folder pointing outside workspace is refused.
    try tmp.dir.createDirPath(io, "ws2/.ymir");
    try tmp.dir.createDirPath(io, "external_dir");
    try create_file(tmp.dir, io, "external_dir/good.lua", "return 1\n");
    const ws2 = try tmp.dir.realPathFileAlloc(io, "ws2", gpa);
    defer gpa.free(ws2);
    const external_dir = try tmp.dir.realPathFileAlloc(io, "external_dir", gpa);
    defer gpa.free(external_dir);
    try tmp.dir.symLink(io, external_dir, "ws2/.ymir/workflows", .{ .is_directory = true });

    var dir_escape = try load_project_workflow(gpa, io, ws2, "good");
    defer dir_escape.deinit(gpa);
    switch (dir_escape) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }
}

test "project_workflows: resolve_workflow overrides native and refuses malformed override" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    // Rejects invalid / .md / traversal names before native lookup.
    var md_res = try resolve_workflow(gpa, io, ws, "solo.md");
    defer md_res.deinit(gpa);
    switch (md_res) {
        .refused => |ref| try testing.expectEqual(RefusalKind.markdown_not_workflow, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Falls back to built-in native workflow when no project file exists.
    var native_res = try resolve_workflow(gpa, io, ws, "solo");
    defer native_res.deinit(gpa);
    switch (native_res) {
        .native => |nw| try testing.expectEqual(native.NativeWorkflow.solo, nw),
        else => return error.TestUnexpectedResult,
    }

    // Unknown name with no project file returns .not_found.
    var unknown_res = try resolve_workflow(gpa, io, ws, "nonexistent");
    defer unknown_res.deinit(gpa);
    try testing.expectEqual(
        std.meta.Tag(ResolvedWorkflow).not_found,
        std.meta.activeTag(unknown_res),
    );

    // Valid project file overrides built-in native strategy of the same name.
    try create_file(tmp.dir, io, ".ymir/workflows/solo.lua", "return 'custom solo'\n");
    var override_res = try resolve_workflow(gpa, io, ws, "solo");
    defer override_res.deinit(gpa);
    switch (override_res) {
        .project_lua => |wf| {
            try testing.expectEqualStrings("solo", wf.name);
            try testing.expectEqualStrings(".ymir/workflows/solo.lua", wf.path);
        },
        else => return error.TestUnexpectedResult,
    }

    // Malformed project override is refused and does NOT silently fall back to native.
    try create_file(tmp.dir, io, ".ymir/workflows/review.lua", "function broken(");
    var bad_override = try resolve_workflow(gpa, io, ws, "review");
    defer bad_override.deinit(gpa);
    switch (bad_override) {
        .refused => |ref| try testing.expectEqual(RefusalKind.syntax_error, ref.kind),
        else => return error.TestUnexpectedResult,
    }
}

test "project_workflows: list_project_workflows sorts valid names and ignores non-workflows" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    // Missing directory returns empty list.
    const empty_list = try list_project_workflows(gpa, io, ws);
    defer free_workflow_list(gpa, empty_list);
    try testing.expectEqual(@as(usize, 0), empty_list.len);

    try create_file(tmp.dir, io, ".ymir/workflows/zeta.lua", "return 1\n");
    try create_file(tmp.dir, io, ".ymir/workflows/alpha.lua", "return 2\n");
    try create_file(tmp.dir, io, ".ymir/workflows/mid_1-test.lua", "return 3\n");
    try create_file(tmp.dir, io, ".ymir/workflows/guide.md", "# skill\n");
    try create_file(tmp.dir, io, ".ymir/workflows/-bad.lua", "return 0\n");
    try create_file(tmp.dir, io, ".ymir/workflows/has space.lua", "return 0\n");
    try create_file(tmp.dir, io, ".ymir/workflows/readme.txt", "ignore\n");
    try tmp.dir.createDirPath(io, ".ymir/workflows/subdir.lua");

    // Outside symlink must be ignored by listing.
    try create_file(tmp.dir, io, "secret.lua", "return 9\n");
    const secret = try tmp.dir.realPathFileAlloc(io, "secret.lua", gpa);
    defer gpa.free(secret);
    try tmp.dir.symLink(io, secret, ".ymir/workflows/escaped.lua", .{});

    const list = try list_project_workflows(gpa, io, ws);
    defer free_workflow_list(gpa, list);

    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("alpha", list[0]);
    try testing.expectEqualStrings("mid_1-test", list[1]);
    try testing.expectEqualStrings("zeta", list[2]);
}

test "project_workflows: name validation runs before filesystem access and never runs Lua" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Nonexistent workspace must still yield name refusal, proving no filesystem call happened.
    var bad = try load_project_workflow(gpa, io, "/nonexistent/ymir/ws/path", "../escape");
    defer bad.deinit(gpa);
    switch (bad) {
        .refused => |ref| try testing.expectEqual(RefusalKind.path_traversal, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    var md = try load_project_workflow(gpa, io, "/nonexistent/ymir/ws/path", "notes.md");
    defer md.deinit(gpa);
    switch (md) {
        .refused => |ref| try testing.expectEqual(RefusalKind.markdown_not_workflow, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Syntax check parses without executing infinite loops or runtime errors.
    const loop_ok = try validate_lua_syntax(gpa, "while true do error('must not run') end\n");
    try testing.expect(loop_ok == null);
}

test "project_workflows: exact size boundary, sibling symlink, and markdown isolation" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    // Exact WORKFLOW_CODE_MAX valid Lua comment + return succeeds.
    const prefix = "return 1\n--";
    const exact = try gpa.alloc(u8, run_module.WORKFLOW_CODE_MAX);
    defer gpa.free(exact);
    @memcpy(exact[0..prefix.len], prefix);
    @memset(exact[prefix.len..], 'x');
    try create_file(tmp.dir, io, ".ymir/workflows/exact.lua", exact);

    var ok_exact = try load_project_workflow(gpa, io, ws, "exact");
    defer ok_exact.deinit(gpa);
    switch (ok_exact) {
        .ok => |wf| try testing.expectEqual(run_module.WORKFLOW_CODE_MAX, wf.code.len),
        else => return error.TestUnexpectedResult,
    }

    // Symlink to a file inside workspace but outside .ymir/workflows is still refused.
    try create_file(tmp.dir, io, "sibling.lua", "return 7\n");
    const sibling = try tmp.dir.realPathFileAlloc(io, "sibling.lua", gpa);
    defer gpa.free(sibling);
    try tmp.dir.symLink(io, sibling, ".ymir/workflows/sibling_link.lua", .{});
    var res_sib = try load_project_workflow(gpa, io, ws, "sibling_link");
    defer res_sib.deinit(gpa);
    switch (res_sib) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Skill .md file in .ymir/workflows is never loaded as a workflow.
    try create_file(tmp.dir, io, ".ymir/workflows/my_skill.md", "# Not a workflow\n");
    var by_stem = try resolve_workflow(gpa, io, ws, "my_skill");
    defer by_stem.deinit(gpa);
    try testing.expectEqual(
        std.meta.Tag(ResolvedWorkflow).not_found,
        std.meta.activeTag(by_stem),
    );
    var by_md = try resolve_workflow(gpa, io, ws, "my_skill.md");
    defer by_md.deinit(gpa);
    switch (by_md) {
        .refused => |ref| try testing.expectEqual(RefusalKind.markdown_not_workflow, ref.kind),
        else => return error.TestUnexpectedResult,
    }
}

fn syntax_oom_probe(gpa: Allocator) error{OutOfMemory}!void {
    if (try validate_lua_syntax(gpa, "local x =")) |diag| gpa.free(diag);
    if (try validate_lua_syntax(gpa, "return { ok = true }")) |diag| gpa.free(diag);
}

test "project_workflows: validate_lua_syntax handles allocation failures without leaking" {
    try testing.checkAllAllocationFailures(testing.allocator, syntax_oom_probe, .{});
}

fn load_oom_probe(gpa: Allocator, io: std.Io, ws: []const u8) error{OutOfMemory}!void {
    const names = [_][]const u8{ "ok_wf", "empty_wf", "bad_syn", "too_big" };
    for (names) |name| {
        var res = try load_project_workflow(gpa, io, ws, name);
        res.deinit(gpa);
    }
}

test "project_workflows: load_project_workflow handles OOM on all paths without double-free" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try create_file(tmp.dir, io, ".ymir/workflows/ok_wf.lua", "return { ok = true }\n");
    try create_file(tmp.dir, io, ".ymir/workflows/empty_wf.lua", "   \n\t  ");
    try create_file(tmp.dir, io, ".ymir/workflows/bad_syn.lua", "local x =");

    const huge = try gpa.alloc(u8, run_module.WORKFLOW_CODE_MAX + 1);
    defer gpa.free(huge);
    @memset(huge, 'a');
    try create_file(tmp.dir, io, ".ymir/workflows/too_big.lua", huge);

    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    try testing.checkAllAllocationFailures(gpa, load_oom_probe, .{ io, ws });
}

test {
    testing.refAllDecls(@This());
}
