//! 3-tier workflow discovery and loading:
//! `<workspace>/.ymir/workflows/<name>.{zon,lua}` > `<home>/.ymir/workflows/<name>.{zon,lua}`
//! > bundled Tier-3 `.zon` defaults.
//!
//! Workflows are declarative `.zon` blueprints (compiled to deterministic Lua) or executable Lua
//! programs validated without executing them. Skills remain `.md` files and are refused.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Parser = @import("../lua/parser.zig");
const paths = @import("../platform/paths.zig");
const run_module = @import("../subagent/run.zig");
const bundled = @import("bundled.zig");
const zon_workflow = @import("zon_workflow.zig");

/// Workspace- or home-relative folder that stores saved Lua workflows.
pub const WORKFLOWS_REL_DIR = ".ymir/workflows";
/// Display prefix for user-tier workflows under `<home>/.ymir/workflows/`.
pub const USER_WORKFLOWS_DISPLAY_DIR = "~/.ymir/workflows";
/// File extensions supported for saved project workflows.
pub const WORKFLOW_EXT = ".lua";
pub const WORKFLOW_ZON_EXT = ".zon";

/// Source format of a saved project or user workflow file.
pub const WorkflowFormat = enum {
    lua,
    zon,
};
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
    ambiguous_format,
    io_error,
};

/// A validated project workflow loaded from `.ymir/workflows/<name>.{lua,zon}`.
pub const LoadedWorkflow = struct {
    name: []u8,
    path: []u8,
    code: []u8,
    format: WorkflowFormat = .lua,
    /// The `.zon` bytes that `code` was compiled from; null for a Lua workflow.
    zon_source: ?[]u8 = null,
    pub fn deinit(self: *LoadedWorkflow, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.path);
        gpa.free(self.code);
        if (self.zon_source) |source| gpa.free(source);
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

/// A validated and confined `.ymir/workflows/<name>.{lua,zon}` path resolved without reading bytes.
pub const ResolvedProjectPath = struct {
    name: []u8,
    rel_path: []u8,
    real_ws: [:0]u8,
    real_target: [:0]u8,
    format: WorkflowFormat = .lua,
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

/// Origin tier of a resolved or cataloged workflow.
pub const CatalogTier = enum {
    project,
    user,
    bundled,
};

/// One entry in the 3-tier workflow discovery catalog (skill-like routing metadata).
pub const CatalogEntry = struct {
    name: []u8,
    tier: CatalogTier,
    format: WorkflowFormat,
    description: []u8,
    when: []u8,
    tags: [][]u8,
    target: ?[]u8,
    /// The `.zon` bytes, from which `contract.zig` renders the inputs; null for Lua.
    zon_source: ?[]u8 = null,

    pub fn deinit(self: *CatalogEntry, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.when);
        for (self.tags) |t| gpa.free(t);
        gpa.free(self.tags);
        if (self.target) |t| gpa.free(t);
        if (self.zon_source) |source| gpa.free(source);
        self.* = undefined;
    }
};

/// Outcome of resolving a workflow name across project, user, and bundled `.zon` tiers.
pub const ResolvedWorkflow = union(enum) {
    project_lua: LoadedWorkflow,
    user_lua: LoadedWorkflow,
    bundled: LoadedWorkflow,
    not_found,
    refused: Refusal,

    pub fn deinit(self: *ResolvedWorkflow, gpa: Allocator) void {
        switch (self.*) {
            .project_lua, .user_lua, .bundled => |*loaded| loaded.deinit(gpa),
            .not_found => {},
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

const WorkflowTier = enum {
    project,
    user,
};

fn resolve_confined_workflow_path(
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    name: []const u8,
    tier: WorkflowTier,
) error{OutOfMemory}!ResolvePathResult {
    if (validate_name(name)) |kind| {
        return .{ .refused = .{
            .kind = kind,
            .detail = try name_refusal_detail(gpa, kind, name),
        } };
    }
    if (root.len == 0) {
        return switch (tier) {
            .project => .{ .refused = .{
                .kind = .outside_root,
                .detail = try gpa.dupe(u8, "workspace root path is empty"),
            } },
            .user => .not_found,
        };
    }

    const root_label = switch (tier) {
        .project => "workspace",
        .user => "home",
    };
    const display_dir = switch (tier) {
        .project => WORKFLOWS_REL_DIR,
        .user => USER_WORKFLOWS_DISPLAY_DIR,
    };

    const cwd = std.Io.Dir.cwd();
    const real_root = cwd.realPathFileAlloc(io, root, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => switch (tier) {
            .user => return .not_found,
            .project => return .{ .refused = .{
                .kind = .io_error,
                .detail = try gpa.print(
                    "cannot resolve {s} root: {s}",
                    .{ root_label, @errorName(err) },
                ),
            } },
        },
        else => return .{ .refused = .{
            .kind = .io_error,
            .detail = try gpa.print(
                "cannot resolve {s} root: {s}",
                .{ root_label, @errorName(err) },
            ),
        } },
    };
    errdefer gpa.free(real_root);

    const workflows_joined = try std.fs.path.join(gpa, &.{ real_root, WORKFLOWS_REL_DIR });
    defer gpa.free(workflows_joined);

    const real_workflows_dir = cwd.realPathFileAlloc(
        io,
        workflows_joined,
        gpa,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => {
            if (is_symlink_or_loop(cwd, io, workflows_joined)) {
                const detail = try gpa.print(
                    "workflows folder is a dangling symlink under {s}",
                    .{root_label},
                );
                gpa.free(real_root);
                return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
            }
            gpa.free(real_root);
            return .not_found;
        },
        error.SymLinkLoop => {
            const detail = try gpa.print(
                "workflows folder is a symlink loop under {s}",
                .{root_label},
            );
            gpa.free(real_root);
            return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
        },
        else => {
            const detail = try gpa.print(
                "cannot resolve workflows folder: {s}",
                .{@errorName(err)},
            );
            gpa.free(real_root);
            return .{ .refused = .{ .kind = .io_error, .detail = detail } };
        },
    };
    defer gpa.free(real_workflows_dir);

    if (!is_strictly_inside(real_workflows_dir, real_root)) {
        const detail = try gpa.print(
            "workflows folder resolves outside the {s} root",
            .{root_label},
        );
        gpa.free(real_root);
        return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
    }

    var lua_cand = try resolve_confined_candidate(
        gpa,
        io,
        cwd,
        real_root,
        real_workflows_dir,
        root_label,
        display_dir,
        name,
        .lua,
        tier,
    );
    switch (lua_cand) {
        .refused => |ref| {
            gpa.free(real_root);
            return .{ .refused = ref };
        },
        .ok, .not_found => {},
    }
    errdefer lua_cand.deinit(gpa);

    var zon_cand = try resolve_confined_candidate(
        gpa,
        io,
        cwd,
        real_root,
        real_workflows_dir,
        root_label,
        display_dir,
        name,
        .zon,
        tier,
    );
    switch (zon_cand) {
        .refused => |ref| {
            lua_cand.deinit(gpa);
            gpa.free(real_root);
            return .{ .refused = ref };
        },
        .ok, .not_found => {},
    }
    errdefer zon_cand.deinit(gpa);

    if (lua_cand == .ok and zon_cand == .ok) {
        lua_cand.deinit(gpa);
        zon_cand.deinit(gpa);
        const detail = try gpa.print(
            "workflow \"{s}\" has both .lua and .zon files under {s}",
            .{ name, display_dir },
        );
        gpa.free(real_root);
        return .{ .refused = .{ .kind = .ambiguous_format, .detail = detail } };
    }

    const picked = if (lua_cand == .ok) blk: {
        const p = lua_cand.ok;
        lua_cand = .not_found;
        break :blk p;
    } else if (zon_cand == .ok) blk: {
        const p = zon_cand.ok;
        zon_cand = .not_found;
        break :blk p;
    } else {
        gpa.free(real_root);
        return .not_found;
    };
    errdefer {
        gpa.free(picked.rel_path);
        gpa.free(picked.real_target);
    }

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);

    return .{ .ok = .{
        .name = owned_name,
        .rel_path = picked.rel_path,
        .real_ws = real_root,
        .real_target = picked.real_target,
        .format = picked.format,
    } };
}

const ConfinedCandidate = struct {
    rel_path: []u8,
    real_target: [:0]u8,
    format: WorkflowFormat,
};

const CandidateResult = union(enum) {
    ok: ConfinedCandidate,
    not_found,
    refused: Refusal,

    fn deinit(self: *CandidateResult, gpa: Allocator) void {
        switch (self.*) {
            .ok => |cand| {
                gpa.free(cand.rel_path);
                gpa.free(cand.real_target);
            },
            .not_found => {},
            .refused => |*ref| ref.deinit(gpa),
        }
        self.* = .not_found;
    }
};

fn ext_for_format(format: WorkflowFormat) []const u8 {
    return switch (format) {
        .lua => WORKFLOW_EXT,
        .zon => WORKFLOW_ZON_EXT,
    };
}

fn format_from_path(path: []const u8) WorkflowFormat {
    if (std.mem.endsWith(u8, path, WORKFLOW_ZON_EXT)) return .zon;
    return .lua;
}

fn resolve_confined_candidate(
    gpa: Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    real_root: [:0]const u8,
    real_workflows_dir: [:0]const u8,
    root_label: []const u8,
    display_dir: []const u8,
    name: []const u8,
    format: WorkflowFormat,
    tier: WorkflowTier,
) error{OutOfMemory}!CandidateResult {
    const ext = ext_for_format(format);
    const filename = try gpa.print("{s}{s}", .{ name, ext });
    defer gpa.free(filename);

    const joined = try std.fs.path.join(gpa, &.{ real_workflows_dir, filename });
    defer gpa.free(joined);

    // Verify literal joined path through kernel lookup (Darwin realpath guard).
    const st = cwd.statFile(io, joined, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            if (is_symlink_or_loop(cwd, io, joined)) {
                const detail = try gpa.print(
                    "workflow file is a dangling symlink under {s}",
                    .{display_dir},
                );
                return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
            }
            return .not_found;
        },
        error.SymLinkLoop => {
            const detail = try gpa.print(
                "workflow file is a symlink loop under {s}",
                .{display_dir},
            );
            return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
        },
        else => {
            const detail = try gpa.print("cannot stat workflow file: {s}", .{@errorName(err)});
            return .{ .refused = .{ .kind = .io_error, .detail = detail } };
        },
    };
    if (st.kind != .file) {
        const detail = try gpa.dupe(u8, "workflow path is not a regular file");
        return .{ .refused = .{ .kind = .io_error, .detail = detail } };
    }

    const real_target = cwd.realPathFileAlloc(io, joined, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {
            if (is_symlink_or_loop(cwd, io, joined)) {
                const detail = try gpa.print(
                    "workflow file is a dangling symlink under {s}",
                    .{display_dir},
                );
                return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
            }
            return .not_found;
        },
        error.SymLinkLoop => {
            const detail = try gpa.print(
                "workflow file is a symlink loop under {s}",
                .{display_dir},
            );
            return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
        },
        else => {
            const detail = try gpa.print("cannot resolve workflow file: {s}", .{@errorName(err)});
            return .{ .refused = .{ .kind = .io_error, .detail = detail } };
        },
    };
    errdefer gpa.free(real_target);

    if (!is_strictly_inside(real_target, real_workflows_dir)) {
        const detail = try gpa.print("workflow file resolves outside {s}", .{display_dir});
        gpa.free(real_target);
        return .{ .refused = .{ .kind = .symlink_escape, .detail = detail } };
    }
    if (!is_strictly_inside(real_target, real_root)) {
        const detail = try gpa.print(
            "workflow file resolves outside the {s} root",
            .{root_label},
        );
        const kind: RefusalKind = switch (tier) {
            .project => .outside_root,
            .user => .symlink_escape,
        };
        gpa.free(real_target);
        return .{ .refused = .{ .kind = kind, .detail = detail } };
    }

    const rel_path = try gpa.print("{s}/{s}{s}", .{ display_dir, name, ext });
    return .{ .ok = .{
        .rel_path = rel_path,
        .real_target = real_target,
        .format = format,
    } };
}

/// Validates `name` and confines `<workspace>/.ymir/workflows/<name>.lua` inside the workspace
/// without reading file bytes or parsing Lua.
pub fn resolve_project_workflow_path(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    name: []const u8,
) error{OutOfMemory}!ResolvePathResult {
    return resolve_confined_workflow_path(gpa, io, workspace, name, .project);
}

/// Validates `name` and confines `<home>/.ymir/workflows/<name>.lua` inside the user's home
/// workflows folder without reading file bytes or parsing Lua.
/// Returns `.not_found` when `home` is empty or `<home>/.ymir/workflows` does not exist.
pub fn resolve_user_workflow_path(
    gpa: Allocator,
    io: std.Io,
    home: []const u8,
    name: []const u8,
) error{OutOfMemory}!ResolvePathResult {
    return resolve_confined_workflow_path(gpa, io, home, name, .user);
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
    var owned_code: ?[]u8 = code;
    errdefer if (owned_code) |buf| gpa.free(buf);
    var zon_source: ?[]u8 = null;
    errdefer if (zon_source) |buf| gpa.free(buf);

    if (code.len > run_module.WORKFLOW_CODE_MAX) {
        const detail = try gpa.print(
            "workflow exceeds {d} byte limit",
            .{run_module.WORKFLOW_CODE_MAX},
        );
        gpa.free(code);
        owned_code = null;
        return make_refused(gpa, .too_large, detail);
    }

    if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
        const detail = try gpa.dupe(u8, "workflow file is empty");
        gpa.free(code);
        owned_code = null;
        return make_refused(gpa, .empty_file, detail);
    }

    const format = format_from_path(rel_path);
    switch (format) {
        .lua => {
            if (try validate_lua_syntax(gpa, code)) |diag| {
                gpa.free(code);
                owned_code = null;
                return make_refused(gpa, .syntax_error, diag);
            }
        },
        .zon => {
            var cb_lua: ?[]u8 = null;
            defer if (cb_lua) |buf| gpa.free(buf);
            if (try zon_workflow.peek_callbacks_path(gpa, code)) |cb_rel| {
                defer gpa.free(cb_rel);
                const dir_name = std.fs.path.dirname(target_path) orelse ".";
                switch (try read_callbacks(gpa, io, dir_name, cb_rel)) {
                    .ok => |bytes| cb_lua = bytes,
                    .refused => |refusal| {
                        gpa.free(code);
                        owned_code = null;
                        return .{ .refused = refusal };
                    },
                }
            }
            const compiled = try zon_workflow.parse_and_compile_with_callbacks(
                gpa,
                code,
                rel_path,
                cb_lua,
            );
            zon_source = code;
            owned_code = null;
            switch (compiled) {
                .invalid => |diag| {
                    gpa.free(code);
                    zon_source = null;
                    return make_refused(gpa, .syntax_error, diag);
                },
                .ok => |lua_code| {
                    owned_code = lua_code;
                    if (try validate_lua_syntax(gpa, lua_code)) |diag| {
                        gpa.free(lua_code);
                        owned_code = null;
                        gpa.free(code);
                        zon_source = null;
                        return make_refused(gpa, .syntax_error, diag);
                    }
                },
            }
        },
    }

    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);

    const owned_path = try gpa.dupe(u8, rel_path);
    errdefer gpa.free(owned_path);

    const final_code = owned_code.?;
    owned_code = null;

    return .{ .ok = .{
        .name = owned_name,
        .path = owned_path,
        .code = final_code,
        .format = format,
        .zon_source = zon_source,
    } };
}

pub const CallbacksResult = union(enum) { ok: []u8, refused: Refusal };

/// Reads the callbacks file `name` of a workflow in `dir_name`; the file must be in that folder.
pub fn read_callbacks(
    gpa: Allocator,
    io: std.Io,
    dir_name: []const u8,
    name: []const u8,
) error{OutOfMemory}!CallbacksResult {
    const cwd = std.Io.Dir.cwd();
    const joined = try std.fs.path.join(gpa, &.{ dir_name, name });
    defer gpa.free(joined);
    if (is_symlink_or_loop(cwd, io, joined)) return .{ .refused = .{
        .kind = .symlink_escape,
        .detail = try gpa.print("callbacks file \"{s}\" must not be a symlink", .{name}),
    } };
    const real_dir = cwd.realPathFileAlloc(io, dir_name, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = .{
            .kind = .io_error,
            .detail = try gpa.print("cannot resolve callbacks dir for \"{s}\"", .{name}),
        } },
    };
    defer gpa.free(real_dir);
    const real_path = cwd.realPathFileAlloc(io, joined, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .refused = .{
            .kind = .io_error,
            .detail = try gpa.print("callbacks file \"{s}\" not found", .{name}),
        } },
        else => return .{ .refused = .{
            .kind = .io_error,
            .detail = try gpa.print(
                "cannot resolve callbacks \"{s}\": {s}",
                .{ name, @errorName(err) },
            ),
        } },
    };
    defer gpa.free(real_path);
    if (!is_strictly_inside(real_path, real_dir)) return .{ .refused = .{
        .kind = .symlink_escape,
        .detail = try gpa.print("callbacks \"{s}\" escapes workflows dir", .{name}),
    } };
    const limit: std.Io.Limit = .limited(run_module.WORKFLOW_CODE_MAX + 1);
    const bytes = cwd.readFileAlloc(io, real_path, gpa, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .refused = .{
            .kind = .too_large,
            .detail = try gpa.print("callbacks file \"{s}\" exceeds byte limit", .{name}),
        } },
        else => return .{ .refused = .{
            .kind = .io_error,
            .detail = try gpa.print(
                "cannot read callbacks \"{s}\": {s}",
                .{ name, @errorName(err) },
            ),
        } },
    };
    if (bytes.len > run_module.WORKFLOW_CODE_MAX) {
        gpa.free(bytes);
        return .{ .refused = .{
            .kind = .too_large,
            .detail = try gpa.print("callbacks file \"{s}\" exceeds byte limit", .{name}),
        } };
    }
    return .{ .ok = bytes };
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

/// Loads and validates `<home>/.ymir/workflows/<name>.lua`.
/// Validates the name before touching the filesystem and enforces strict symlink containment.
/// Returns `.not_found` when `home` is empty or `<home>/.ymir/workflows` does not exist.
pub fn load_user_workflow(
    gpa: Allocator,
    io: std.Io,
    home: []const u8,
    name: []const u8,
) error{OutOfMemory}!LoadResult {
    var resolved = try resolve_user_workflow_path(gpa, io, home, name);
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

/// Resolves a workflow name across 3 tiers:
/// `<workspace>/.ymir/workflows/<name>.{zon,lua}` > `<home>/.ymir/workflows/<name>.{zon,lua}`
/// > bundled Tier-3 `.zon` defaults.
/// Invalid names and malformed/refused tier files return `.refused` without silent fallback.
pub fn resolve_workflow(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    home: []const u8,
    name: []const u8,
) error{OutOfMemory}!ResolvedWorkflow {
    if (validate_name(name)) |kind| {
        return .{ .refused = .{
            .kind = kind,
            .detail = try name_refusal_detail(gpa, kind, name),
        } };
    }

    if (workspace.len > 0) {
        switch (try load_project_workflow(gpa, io, workspace, name)) {
            .ok => |wf| return .{ .project_lua = wf },
            .refused => |ref| return .{ .refused = ref },
            .not_found => {},
        }
    }

    switch (try load_user_workflow(gpa, io, home, name)) {
        .ok => |wf| return .{ .user_lua = wf },
        .refused => |ref| return .{ .refused = ref },
        .not_found => {},
    }

    if (try load_bundled_workflow(gpa, name)) |res| {
        return switch (res) {
            .ok => |wf| .{ .bundled = wf },
            .refused => |ref| .{ .refused = ref },
            .not_found => .not_found,
        };
    }
    return .not_found;
}

/// Adds the `.callbacks` file names that the `.zon` workflows in `dir_path` declare: such a
/// `.lua` file is a helper module of a workflow, not a workflow of its own (backlog #3532).
fn collect_callbacks_names(
    gpa: Allocator,
    io: std.Io,
    dir_path: []const u8,
    names: *std.ArrayList([]u8),
) error{OutOfMemory}!void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var iter = dir.iterate();
    var seen: usize = 0;
    while (seen < LIST_MAX) : (seen += 1) {
        const entry = (iter.next(io) catch break) orelse break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, WORKFLOW_ZON_EXT)) continue;
        const limit: std.Io.Limit = .limited(run_module.WORKFLOW_CODE_MAX + 1);
        const source = dir.readFileAlloc(io, entry.name, gpa, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(source);
        const name = (try zon_workflow.peek_callbacks_path(gpa, source)) orelse continue;
        names.append(gpa, name) catch |err| {
            gpa.free(name);
            return err;
        };
    }
}

fn is_listed(names: []const []const u8, name: []const u8) bool {
    for (names) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn append_workflows_in_root(
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    names: *std.ArrayList([]u8),
) error{OutOfMemory}!void {
    if (root.len == 0) return;

    const cwd = std.Io.Dir.cwd();
    const real_root = cwd.realPathFileAlloc(io, root, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer gpa.free(real_root);

    const workflows_joined = try std.fs.path.join(gpa, &.{ real_root, WORKFLOWS_REL_DIR });
    defer gpa.free(workflows_joined);

    const real_workflows_dir = cwd.realPathFileAlloc(
        io,
        workflows_joined,
        gpa,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer gpa.free(real_workflows_dir);

    if (!is_strictly_inside(real_workflows_dir, real_root)) {
        return;
    }

    var dir = cwd.openDir(io, real_workflows_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var helpers: std.ArrayList([]u8) = .empty;
    defer {
        for (helpers.items) |item| gpa.free(item);
        helpers.deinit(gpa);
    }
    try collect_callbacks_names(gpa, io, real_workflows_dir, &helpers);

    var iter = dir.iterate();
    var added: usize = 0;
    while (added < LIST_MAX) {
        const maybe_entry = iter.next(io) catch break;
        const entry = maybe_entry orelse break;

        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }

        const stem: []const u8 = if (std.mem.endsWith(u8, entry.name, WORKFLOW_EXT))
            entry.name[0 .. entry.name.len - WORKFLOW_EXT.len]
        else if (std.mem.endsWith(u8, entry.name, WORKFLOW_ZON_EXT))
            entry.name[0 .. entry.name.len - WORKFLOW_ZON_EXT.len]
        else
            continue;
        if (validate_name(stem) != null) continue;
        if (std.mem.endsWith(u8, entry.name, WORKFLOW_EXT) and
            is_listed(helpers.items, entry.name)) continue;

        if (entry.kind == .sym_link) {
            if (!try symlink_entry_contained(gpa, io, real_workflows_dir, entry.name)) {
                continue;
            }
        }

        try names.ensureUnusedCapacity(gpa, 1);
        names.appendAssumeCapacity(try gpa.dupe(u8, stem));
        added += 1;
    }
}

fn dedup_sorted_names(gpa: Allocator, names: *std.ArrayList([]u8)) void {
    if (names.items.len <= 1) return;
    var write_idx: usize = 1;
    for (names.items[1..]) |item| {
        if (std.mem.eql(u8, names.items[write_idx - 1], item)) {
            gpa.free(item);
        } else {
            names.items[write_idx] = item;
            write_idx += 1;
        }
    }
    names.items.len = write_idx;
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

    try append_workflows_in_root(gpa, io, workspace, &names);
    std.mem.sort([]u8, names.items, {}, less_than_bytes);
    dedup_sorted_names(gpa, &names);
    return names.toOwnedSlice(gpa);
}

/// Loads and compiles a Tier-3 bundled `.zon` workflow by name, or returns `null` if absent.
pub fn load_bundled_workflow(
    gpa: Allocator,
    name: []const u8,
) error{OutOfMemory}!?LoadResult {
    const entry = bundled.lookup(name) orelse return null;
    const display = try std.fmt.allocPrint(gpa, "bundled:{s}.zon", .{entry.name});
    errdefer gpa.free(display);
    const compiled = try zon_workflow.parse_and_compile(gpa, entry.source, display);
    switch (compiled) {
        .invalid => |diag| {
            gpa.free(display);
            return make_refused(gpa, .syntax_error, diag);
        },
        .ok => |lua_code| {
            errdefer gpa.free(lua_code);
            const owned_name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(owned_name);
            return .{ .ok = .{
                .name = owned_name,
                .path = display,
                .code = lua_code,
                .format = .zon,
                .zon_source = try gpa.dupe(u8, entry.source),
            } };
        },
    }
}

/// Returns true when `name` matches one of the Tier-3 bundled `.zon` workflow defaults.
pub fn is_bundled_name(name: []const u8) bool {
    return bundled.lookup(name) != null;
}

/// Returns true when `path` is a canonical Tier-1 (`.ymir/workflows/<name>.{zon,lua}`),
/// Tier-2 (`~/.ymir/workflows/<name>.{zon,lua}`), or Tier-3 (`bundled:<name>.zon`)
/// template path matching `name`. Pure string check with no filesystem I/O.
pub fn is_template_path_for_name(path: []const u8, name: []const u8) bool {
    if (path.len == 0 or name.len == 0) return false;
    if (validate_name(name) != null) return false;
    const bundled_prefix = "bundled:";
    if (std.mem.startsWith(u8, path, bundled_prefix) and
        std.mem.endsWith(u8, path, WORKFLOW_ZON_EXT))
    {
        const stem = path[bundled_prefix.len .. path.len - WORKFLOW_ZON_EXT.len];
        return std.mem.eql(u8, stem, name) and is_bundled_name(stem);
    }
    const user_prefix = USER_WORKFLOWS_DISPLAY_DIR ++ "/";
    const project_prefix = WORKFLOWS_REL_DIR ++ "/";
    const file_part = if (std.mem.startsWith(u8, path, user_prefix))
        path[user_prefix.len..]
    else blk: {
        const project_path = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        if (!std.mem.startsWith(u8, project_path, project_prefix)) return false;
        break :blk project_path[project_prefix.len..];
    };
    const stem = if (std.mem.endsWith(u8, file_part, WORKFLOW_ZON_EXT))
        file_part[0 .. file_part.len - WORKFLOW_ZON_EXT.len]
    else if (std.mem.endsWith(u8, file_part, WORKFLOW_EXT))
        file_part[0 .. file_part.len - WORKFLOW_EXT.len]
    else
        return false;
    return std.mem.eql(u8, stem, name);
}

/// Returns true when `name` resolves to a reusable workflow template in any tier:
/// Tier-3 bundled `.zon` defaults, Tier-1 `<workspace>/.ymir/workflows/<name>.{zon,lua}`,
/// or Tier-2 `<home>/.ymir/workflows/<name>.{zon,lua}`.
pub fn is_template_name(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    home: []const u8,
    name: []const u8,
) error{OutOfMemory}!bool {
    if (is_bundled_name(name)) return true;
    if (validate_name(name) != null) return false;
    if (workspace.len > 0) {
        var project_res = try resolve_project_workflow_path(gpa, io, workspace, name);
        defer project_res.deinit(gpa);
        if (project_res == .ok) return true;
    }
    if (home.len > 0) {
        var user_res = try resolve_user_workflow_path(gpa, io, home, name);
        defer user_res.deinit(gpa);
        if (user_res == .ok) return true;
    }
    return false;
}
/// Lists sorted deduplicated available workflow names across all 3 tiers:
/// project `.ymir/workflows/`, user `~/.ymir/workflows/`, and bundled Tier-3 `.zon` defaults.
pub fn list_workflows(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    home: []const u8,
) error{OutOfMemory}![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |item| gpa.free(item);
        names.deinit(gpa);
    }

    try append_workflows_in_root(gpa, io, workspace, &names);
    try append_workflows_in_root(gpa, io, home, &names);
    for (bundled.ENTRIES) |entry| {
        try names.ensureUnusedCapacity(gpa, 1);
        names.appendAssumeCapacity(try gpa.dupe(u8, entry.name));
    }

    std.mem.sort([]u8, names.items, {}, less_than_bytes);
    dedup_sorted_names(gpa, &names);
    return names.toOwnedSlice(gpa);
}

/// Lists sorted, deduplicated workflow catalog metadata across all 3 tiers.
pub fn list_catalog(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    home: []const u8,
) error{OutOfMemory}![]CatalogEntry {
    const names = try list_workflows(gpa, io, workspace, home);
    defer free_workflow_list(gpa, names);

    var out: std.ArrayList(CatalogEntry) = .empty;
    errdefer {
        for (out.items) |*item| item.deinit(gpa);
        out.deinit(gpa);
    }

    for (names) |name| {
        if (try read_catalog_entry(gpa, io, workspace, home, name)) |entry| {
            try out.append(gpa, entry);
        }
    }
    return out.toOwnedSlice(gpa);
}

pub fn free_catalog(gpa: Allocator, list: []CatalogEntry) void {
    for (list) |*entry| entry.deinit(gpa);
    gpa.free(list);
}

fn read_catalog_entry(
    gpa: Allocator,
    io: std.Io,
    workspace: []const u8,
    home: []const u8,
    name: []const u8,
) error{OutOfMemory}!?CatalogEntry {
    if (try read_file_catalog_entry(gpa, io, workspace, name, .project)) |e| return e;
    if (try read_file_catalog_entry(gpa, io, home, name, .user)) |e| return e;
    if (bundled.lookup(name)) |entry| {
        var meta = try zon_workflow.parse_meta(gpa, entry.source, entry.name);
        defer meta.deinit(gpa);
        switch (meta) {
            .ok => |m| return try catalog_from_meta(
                gpa,
                entry.name,
                .bundled,
                m,
                entry.source,
            ),
            .invalid => return null,
        }
    }
    return null;
}

fn read_file_catalog_entry(
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    name: []const u8,
    tier: CatalogTier,
) error{OutOfMemory}!?CatalogEntry {
    if (root.len == 0) return null;
    const scope: WorkflowTier = if (tier == .project) .project else .user;
    var path_res = try resolve_confined_workflow_path(gpa, io, root, name, scope);
    defer path_res.deinit(gpa);
    const resolved = switch (path_res) {
        .ok => |p| p,
        .not_found, .refused => return null,
    };
    const cwd = std.Io.Dir.cwd();
    const bytes = cwd.readFileAlloc(
        io,
        resolved.real_target,
        gpa,
        .limited(run_module.WORKFLOW_CODE_MAX + 1),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(bytes);
    if (resolved.format == .zon) {
        var meta = try zon_workflow.parse_meta(gpa, bytes, resolved.rel_path);
        defer meta.deinit(gpa);
        switch (meta) {
            .ok => |m| return try catalog_from_meta(gpa, name, tier, m, bytes),
            .invalid => return null,
        }
    }
    const first_nl = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    const line0 = std.mem.trim(u8, bytes[0..first_nl], " \t\r");
    const desc_slice = if (std.mem.startsWith(u8, line0, "--"))
        std.mem.trim(u8, line0[2..], " \t-")
    else
        "Custom Lua workflow";
    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    const owned_desc = try gpa.dupe(u8, desc_slice);
    errdefer gpa.free(owned_desc);
    const owned_when = try gpa.dupe(u8, "");
    errdefer gpa.free(owned_when);
    return .{
        .name = owned_name,
        .tier = tier,
        .format = .lua,
        .description = owned_desc,
        .when = owned_when,
        .tags = &.{},
        .target = null,
    };
}

fn catalog_from_meta(
    gpa: Allocator,
    name: []const u8,
    tier: CatalogTier,
    m: zon_workflow.WorkflowMeta,
    source: []const u8,
) error{OutOfMemory}!CatalogEntry {
    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    const owned_desc = try gpa.dupe(u8, m.description);
    errdefer gpa.free(owned_desc);
    const owned_when = try gpa.dupe(u8, m.when);
    errdefer gpa.free(owned_when);
    var tags = try gpa.alloc([]u8, m.tags.len);
    var done: usize = 0;
    errdefer {
        for (tags[0..done]) |t| gpa.free(t);
        gpa.free(tags);
    }
    for (m.tags, 0..) |t, i| {
        tags[i] = try gpa.dupe(u8, t);
        done = i + 1;
    }
    const owned_target = if (m.target) |t| try gpa.dupe(u8, t) else null;
    errdefer if (owned_target) |t| gpa.free(t);
    const owned_source = try gpa.dupe(u8, source);
    return .{
        .name = owned_name,
        .tier = tier,
        .format = .zon,
        .description = owned_desc,
        .when = owned_when,
        .tags = tags,
        .target = owned_target,
        .zon_source = owned_source,
    };
}

/// Frees a slice of workflow names returned by `list_project_workflows` or `list_workflows`.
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

fn is_symlink_or_loop(cwd: std.Io.Dir, io: std.Io, path: []const u8) bool {
    const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.SymLinkLoop => return true,
        else => return false,
    };
    return st.kind == .sym_link;
}

pub fn is_strictly_inside(path: []const u8, folder: []const u8) bool {
    if (path.len == 0 or folder.len == 0) return false;
    return paths.is_inside(.native, path, folder) and !paths.equal(.native, path, folder);
}

fn make_refused(gpa: Allocator, kind: RefusalKind, detail: []u8) LoadResult {
    _ = gpa;
    assert(detail.len > 0);
    return .{ .refused = .{ .kind = kind, .detail = detail } };
}

pub fn name_refusal_detail(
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
        .ambiguous_format,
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
    var md_res = try resolve_workflow(gpa, io, ws, "", "solo.md");
    defer md_res.deinit(gpa);
    switch (md_res) {
        .refused => |ref| try testing.expectEqual(RefusalKind.markdown_not_workflow, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Without a project or user file, native workflow name resolves to .native.
    var native_res = try resolve_workflow(gpa, io, ws, "", "solo");
    defer native_res.deinit(gpa);
    switch (native_res) {
        .bundled => |wf| try testing.expectEqualStrings("solo", wf.name),
        else => return error.TestUnexpectedResult,
    }

    // Unknown name without a project or user file returns .not_found.
    var unknown_res = try resolve_workflow(gpa, io, ws, "", "nonexistent");
    defer unknown_res.deinit(gpa);
    try testing.expectEqual(
        std.meta.Tag(ResolvedWorkflow).not_found,
        std.meta.activeTag(unknown_res),
    );

    // Valid project file overrides built-in native strategy of the same name.
    try create_file(tmp.dir, io, ".ymir/workflows/solo.lua", "return 'custom solo'\n");
    var override_res = try resolve_workflow(gpa, io, ws, "", "solo");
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
    var bad_override = try resolve_workflow(gpa, io, ws, "", "review");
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
    var by_stem = try resolve_workflow(gpa, io, ws, "", "my_skill");
    defer by_stem.deinit(gpa);
    try testing.expectEqual(
        std.meta.Tag(ResolvedWorkflow).not_found,
        std.meta.activeTag(by_stem),
    );
    var by_md = try resolve_workflow(gpa, io, ws, "", "my_skill.md");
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

test "project_workflows: 3-tier precedence project > user > native" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "home");
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home);

    // Empty home or missing ~/.ymir/workflows returns .not_found without error.
    var empty_home = try load_user_workflow(gpa, io, "", "lane");
    defer empty_home.deinit(gpa);
    try testing.expectEqual(LoadResult.not_found, empty_home);

    var missing_dir = try load_user_workflow(gpa, io, home, "lane");
    defer missing_dir.deinit(gpa);
    try testing.expectEqual(LoadResult.not_found, missing_dir);

    // Tier 3: native `lane` resolves when neither project nor user file exists.
    var t3 = try resolve_workflow(gpa, io, ws, home, "lane");
    defer t3.deinit(gpa);
    switch (t3) {
        .bundled => |wf| try testing.expectEqualStrings("lane", wf.name),
        else => return error.TestUnexpectedResult,
    }

    // Tier 2: user `.lua` overrides native `lane` when project `.lua` is absent.
    try create_file(tmp.dir, io, "home/.ymir/workflows/lane.lua", "return 'user lane'\n");
    var t2 = try resolve_workflow(gpa, io, ws, home, "lane");
    defer t2.deinit(gpa);
    switch (t2) {
        .user_lua => |wf| {
            try testing.expectEqualStrings("lane", wf.name);
            try testing.expectEqualStrings("~/.ymir/workflows/lane.lua", wf.path);
            try testing.expectEqualStrings("return 'user lane'\n", wf.code);
        },
        else => return error.TestUnexpectedResult,
    }

    // Tier 1: project `.lua` overrides both user `.lua` and native `lane`.
    try create_file(tmp.dir, io, "ws/.ymir/workflows/lane.lua", "return 'project lane'\n");
    var t1 = try resolve_workflow(gpa, io, ws, home, "lane");
    defer t1.deinit(gpa);
    switch (t1) {
        .project_lua => |wf| {
            try testing.expectEqualStrings("lane", wf.name);
            try testing.expectEqualStrings(".ymir/workflows/lane.lua", wf.path);
            try testing.expectEqualStrings("return 'project lane'\n", wf.code);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "project_workflows: fail-closed on broken syntax or symlink escape across tiers" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try tmp.dir.createDirPath(io, "home/.ymir/workflows");
    try create_file(tmp.dir, io, "outside.lua", "return 'escaped'\n");

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home);
    const outside = try tmp.dir.realPathFileAlloc(io, "outside.lua", gpa);
    defer gpa.free(outside);

    // Valid user `lane` exists, plus native `lane`.
    try create_file(tmp.dir, io, "home/.ymir/workflows/lane.lua", "return 'valid user'\n");

    // 1. Broken syntax in project `lane` -> .refused (does NOT fall back to user or native).
    try create_file(tmp.dir, io, "ws/.ymir/workflows/lane.lua", "local broken =");
    var proj_syn = try resolve_workflow(gpa, io, ws, home, "lane");
    defer proj_syn.deinit(gpa);
    switch (proj_syn) {
        .refused => |ref| try testing.expectEqual(RefusalKind.syntax_error, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 2. Symlink escape in project `solo` -> .refused (does NOT fall back to user or native).
    try create_file(tmp.dir, io, "home/.ymir/workflows/solo.lua", "return 'valid user solo'\n");
    try tmp.dir.symLink(io, outside, "ws/.ymir/workflows/solo.lua", .{});
    var proj_sym = try resolve_workflow(gpa, io, ws, home, "solo");
    defer proj_sym.deinit(gpa);
    switch (proj_sym) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 3. Broken syntax in user `review` -> .refused (does NOT fall back to native).
    try create_file(tmp.dir, io, "home/.ymir/workflows/review.lua", "function broken(");
    var user_syn = try resolve_workflow(gpa, io, ws, home, "review");
    defer user_syn.deinit(gpa);
    switch (user_syn) {
        .refused => |ref| try testing.expectEqual(RefusalKind.syntax_error, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 4. Symlink escape in user `design` -> .refused (does NOT fall back to native).
    try tmp.dir.symLink(io, outside, "home/.ymir/workflows/design.lua", .{});
    var user_sym = try resolve_workflow(gpa, io, ws, home, "design");
    defer user_sym.deinit(gpa);
    switch (user_sym) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 5. User symlink to a file inside home but outside ~/.ymir/workflows -> .symlink_escape.
    try create_file(tmp.dir, io, "home/sibling.lua", "return 1\n");
    const home_sib = try tmp.dir.realPathFileAlloc(io, "home/sibling.lua", gpa);
    defer gpa.free(home_sib);
    try tmp.dir.symLink(io, home_sib, "home/.ymir/workflows/docs.lua", .{});
    var user_sib = try resolve_workflow(gpa, io, ws, home, "docs");
    defer user_sib.deinit(gpa);
    switch (user_sib) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 6. Symlinked `<home>/.ymir/workflows` directory escaping home -> .symlink_escape.
    try tmp.dir.createDirPath(io, "home_esc/.ymir");
    try tmp.dir.createDirPath(io, "ext_user_dir");
    try create_file(tmp.dir, io, "ext_user_dir/plain.lua", "return 9\n");
    const home_esc = try tmp.dir.realPathFileAlloc(io, "home_esc", gpa);
    defer gpa.free(home_esc);
    const ext_user_dir = try tmp.dir.realPathFileAlloc(io, "ext_user_dir", gpa);
    defer gpa.free(ext_user_dir);
    try tmp.dir.symLink(io, ext_user_dir, "home_esc/.ymir/workflows", .{ .is_directory = true });
    var user_dir_esc = try resolve_workflow(gpa, io, ws, home_esc, "plain");
    defer user_dir_esc.deinit(gpa);
    switch (user_dir_esc) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }
}

test "project_workflows: list_workflows merges deduplicated sorted names across 3 tiers" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try tmp.dir.createDirPath(io, "home/.ymir/workflows");
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home);

    // Duplicates across tiers (`lane` in all 3, `shared` in project+user) plus unique entries.
    try create_file(tmp.dir, io, "ws/.ymir/workflows/lane.lua", "return 1\n");
    try create_file(tmp.dir, io, "ws/.ymir/workflows/shared.lua", "return 2\n");
    try create_file(tmp.dir, io, "ws/.ymir/workflows/proj_only.lua", "return 3\n");
    try create_file(tmp.dir, io, "home/.ymir/workflows/lane.lua", "return 4\n");
    try create_file(tmp.dir, io, "home/.ymir/workflows/shared.lua", "return 5\n");
    try create_file(tmp.dir, io, "home/.ymir/workflows/user_only.lua", "return 6\n");
    try create_file(tmp.dir, io, "home/.ymir/workflows/skill.md", "# ignore\n");

    const list = try list_workflows(gpa, io, ws, home);
    defer free_workflow_list(gpa, list);

    // Strictly sorted with zero duplicates.
    for (list[1..], 0..) |item, i| {
        try testing.expectEqual(std.math.Order.lt, std.mem.order(u8, list[i], item));
    }

    // Contains project, user, shared, and every built-in native tag.
    var found_proj = false;
    var found_user = false;
    var found_shared = false;
    var found_skill = false;
    for (list) |item| {
        if (std.mem.eql(u8, item, "proj_only")) found_proj = true;
        if (std.mem.eql(u8, item, "user_only")) found_user = true;
        if (std.mem.eql(u8, item, "shared")) found_shared = true;
        if (std.mem.eql(u8, item, "skill")) found_skill = true;
    }
    try testing.expect(found_proj);
    try testing.expect(found_user);
    try testing.expect(found_shared);
    try testing.expect(!found_skill);

    try testing.expectEqual(bundled.ENTRIES.len + 3, list.len);
    for (bundled.ENTRIES) |entry| {
        var found = false;
        for (list) |item| {
            if (std.mem.eql(u8, item, entry.name)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "project_workflows: dangling symlinks in tier 1 and tier 2 fail closed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try tmp.dir.createDirPath(io, "home/.ymir/workflows");
    try create_file(tmp.dir, io, "home/.ymir/workflows/lane.lua", "return 'user'\n");

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home);

    // 1. Dangling file symlink in Tier 1 must fail closed (no fallback to Tier 2 or native).
    try tmp.dir.symLink(io, "missing_tier1_target.lua", "ws/.ymir/workflows/lane.lua", .{});
    var t1_file = try resolve_workflow(gpa, io, ws, home, "lane");
    defer t1_file.deinit(gpa);
    switch (t1_file) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 2. Dangling file symlink in Tier 2 must fail closed (no fallback to Tier 3 native).
    try tmp.dir.symLink(io, "missing_tier2_target.lua", "home/.ymir/workflows/docs.lua", .{});
    var t2_file = try resolve_workflow(gpa, io, ws, home, "docs");
    defer t2_file.deinit(gpa);
    switch (t2_file) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 3. Dangling directory symlink in Tier 1 must fail closed (no fallback to Tier 2 or native).
    try tmp.dir.createDirPath(io, "ws_dangling/.ymir");
    try tmp.dir.symLink(
        io,
        "missing_tier1_dir",
        "ws_dangling/.ymir/workflows",
        .{ .is_directory = true },
    );
    const ws_dangling = try tmp.dir.realPathFileAlloc(io, "ws_dangling", gpa);
    defer gpa.free(ws_dangling);
    var t1_dir = try resolve_workflow(gpa, io, ws_dangling, home, "lane");
    defer t1_dir.deinit(gpa);
    switch (t1_dir) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // 4. Dangling directory symlink in Tier 2 must fail closed (no fallback to Tier 3 native).
    try tmp.dir.createDirPath(io, "ws_empty");
    try tmp.dir.createDirPath(io, "home_dangling/.ymir");
    try tmp.dir.symLink(
        io,
        "missing_tier2_dir",
        "home_dangling/.ymir/workflows",
        .{ .is_directory = true },
    );
    const ws_empty = try tmp.dir.realPathFileAlloc(io, "ws_empty", gpa);
    defer gpa.free(ws_empty);
    const home_dangling = try tmp.dir.realPathFileAlloc(io, "home_dangling", gpa);
    defer gpa.free(home_dangling);
    var t2_dir = try resolve_workflow(gpa, io, ws_empty, home_dangling, "docs");
    defer t2_dir.deinit(gpa);
    switch (t2_dir) {
        .refused => |ref| try testing.expectEqual(RefusalKind.symlink_escape, ref.kind),
        else => return error.TestUnexpectedResult,
    }
}

fn list_workflows_oom_probe(
    gpa: Allocator,
    io: std.Io,
    ws: []const u8,
    home: []const u8,
) error{OutOfMemory}!void {
    const list = try list_workflows(gpa, io, ws, home);
    defer free_workflow_list(gpa, list);
}

test "project_workflows: list_workflows does not leak under allocation failure" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try tmp.dir.createDirPath(io, "home/.ymir/workflows");
    try create_file(tmp.dir, io, "ws/.ymir/workflows/alpha.lua", "return 1\n");
    try create_file(tmp.dir, io, "ws/.ymir/workflows/lane.lua", "return 2\n");
    try create_file(tmp.dir, io, "home/.ymir/workflows/beta.lua", "return 3\n");
    try create_file(tmp.dir, io, "home/.ymir/workflows/lane.lua", "return 4\n");

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home);

    try testing.checkAllAllocationFailures(gpa, list_workflows_oom_probe, .{
        io,
        ws,
        home,
    });
}
test "project_workflows: loads, validates, resolves, and lists declarative .zon workflows" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try tmp.dir.createDirPath(io, "home/.ymir/workflows");
    try create_file(
        tmp.dir,
        io,
        "ws/.ymir/workflows/feature.zon",
        \\.{
        \\    .name = "feature",
        \\    .max_revisions = 2,
        \\    .stages = .{
        \\        .{ .id = "draft", .kind = .agent, .role = .code, .task = "{task}", .on_ok = "verify" },
        \\        .{ .id = "verify", .kind = .check, .of = "draft", .on_ok = "done", .on_fail = "draft" },
        \\    },
        \\}
        ,
    );
    try create_file(tmp.dir, io, "home/.ymir/workflows/feature.lua", "return 'user'\n");
    try create_file(
        tmp.dir,
        io,
        "ws/.ymir/workflows/broken.zon",
        ".{ .unknown_key = 1, .stages = .{ .{ .id = \"a\", .kind = .check } } }",
    );
    try create_file(tmp.dir, io, "ws/.ymir/workflows/dup.lua", "return 1\n");
    try create_file(
        tmp.dir,
        io,
        "ws/.ymir/workflows/dup.zon",
        ".{ .stages = .{ .{ .id = \"a\", .kind = .check } } }",
    );

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", gpa);
    defer gpa.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", gpa);
    defer gpa.free(home);

    // Tier 1 .zon overrides tier 2 .lua and compiles to valid Lua.
    var resolved = try resolve_workflow(gpa, io, ws, home, "feature");
    defer resolved.deinit(gpa);
    switch (resolved) {
        .project_lua => |wf| {
            try testing.expectEqual(WorkflowFormat.zon, wf.format);
            try testing.expectEqualStrings(".ymir/workflows/feature.zon", wf.path);
            try testing.expect(std.mem.find(u8, wf.code, "subagent.code") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    // Malformed .zon fails closed without falling back.
    var bad = try resolve_workflow(gpa, io, ws, home, "broken");
    defer bad.deinit(gpa);
    switch (bad) {
        .refused => |ref| try testing.expectEqual(RefusalKind.syntax_error, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Both .lua and .zon in the same tier fail closed as ambiguous_format.
    var dup = try resolve_workflow(gpa, io, ws, home, "dup");
    defer dup.deinit(gpa);
    switch (dup) {
        .refused => |ref| try testing.expectEqual(RefusalKind.ambiguous_format, ref.kind),
        else => return error.TestUnexpectedResult,
    }

    // Listing includes .zon workflows and deduplicates stems.
    const listed = try list_project_workflows(gpa, io, ws);
    defer free_workflow_list(gpa, listed);
    try testing.expectEqual(@as(usize, 3), listed.len);
    try testing.expectEqualStrings("broken", listed[0]);
    try testing.expectEqualStrings("dup", listed[1]);
    try testing.expectEqualStrings("feature", listed[2]);
}

test {
    testing.refAllDecls(@This());
}
