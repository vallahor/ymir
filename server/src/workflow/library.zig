//! The workflow files of the three tiers for a client: list, read, check and save. It keeps the
//! source and the faults of a broken file, so that a client can show and correct them.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const bundled = @import("bundled.zig");
const graph = @import("graph.zig");
const project_workflows = @import("project_workflows.zig");
const protocol = @import("../wire/protocol.zig");
const run_module = @import("../subagent/run.zig");
const write_target = @import("../platform/write_target.zig");
const zon_workflow = @import("zon_workflow.zig");

const Diagnostic = protocol.WorkflowDiagnostic;
const Format = protocol.WorkflowFormat;
const Tier = protocol.WorkflowTier;

/// The start of the path of a bundled workflow in a run row.
const BUNDLED_PREFIX = "bundled:";
const HOME_PREFIX = "~/";
const USER_PREFIX = project_workflows.USER_WORKFLOWS_DISPLAY_DIR ++ "/";
const PROJECT_PREFIX = project_workflows.WORKFLOWS_REL_DIR ++ "/";
const SOURCE_TOO_LARGE = std.fmt.comptimePrint(
    "the source is larger than {d} bytes",
    .{run_module.WORKFLOW_CODE_MAX},
);

/// The folders that hold `.ymir/workflows`; "": the tier has no files.
pub const Roots = struct {
    project: []const u8,
    home: []const u8,

    fn of(roots: Roots, tier: Tier) []const u8 {
        return switch (tier) {
            .project => roots.project,
            .user => roots.home,
            .bundled => "",
        };
    }
};

pub const Checked = union(enum) {
    /// `code` is the Lua that the workflow runs.
    zon: struct { spec: zon_workflow.WorkflowSpec, code: []const u8 },
    lua: []const u8,
    faults: []const Diagnostic,
};

pub const Source = struct {
    name: []const u8,
    tier: Tier,
    format: Format = .zon,
    /// Relative to the root of the tier; the folder when no one file has the name.
    path: []const u8,
    text: []const u8 = "",
    checked: Checked,

    /// The path as a run row holds it: it names the tier too.
    pub fn run_path(source: Source, arena: Allocator) error{OutOfMemory}![]const u8 {
        return switch (source.tier) {
            .project => source.path,
            .user => arena.print(HOME_PREFIX ++ "{s}", .{source.path}),
            .bundled => arena.print(BUNDLED_PREFIX ++ "{s}", .{source.path}),
        };
    }
};

pub const Found = union(enum) {
    ok: Source,
    not_found,
    /// The name is not safe.
    refused: []const u8,
};

pub const Saved = union(enum) {
    /// Relative to the root of the tier.
    ok: []const u8,
    faults: []const Diagnostic,
    refused: []const u8,
};

/// Every name of the three tiers, sorted, each from the tier that wins. A broken file stays in
/// the list with its fault: the same name in a lower tier does not hide it.
pub fn catalog(
    arena: Allocator,
    io: std.Io,
    roots: Roots,
) error{OutOfMemory}![]const protocol.WorkflowCatalogEntry {
    const names = try project_workflows.list_workflows(arena, io, roots.project, roots.home);
    var entries: std.ArrayList(protocol.WorkflowCatalogEntry) =
        try .initCapacity(arena, names.len);
    for (names) |name| {
        const source = switch (try read(arena, io, roots, name, null)) {
            .ok => |source| source,
            .not_found, .refused => continue,
        };
        var entry: protocol.WorkflowCatalogEntry = .{
            .name = source.name,
            .tier = source.tier,
            .format = source.format,
            .path = source.path,
        };
        switch (source.checked) {
            .zon => |*zon| {
                entry.description = zon.spec.description;
                entry.when = zon.spec.when;
                entry.tags = zon.spec.tags;
                entry.inputs = try graph.inputs_of(arena, &zon.spec);
                entry.stages_summary = try graph.summary_of(arena, &zon.spec);
            },
            .lua => {},
            .faults => |faults| entry.parse_error = try faults_text(arena, faults),
        }
        entries.appendAssumeCapacity(entry);
    }
    return entries.items;
}

/// The workflow `name` of `tier`; `tier` null: of the first tier that has it.
pub fn read(
    arena: Allocator,
    io: std.Io,
    roots: Roots,
    name: []const u8,
    tier: ?Tier,
) error{OutOfMemory}!Found {
    if (project_workflows.validate_name(name)) |kind|
        return .{ .refused = try project_workflows.name_refusal_detail(arena, kind, name) };
    for (std.enums.values(Tier)) |at| {
        if (tier) |only| if (only != at) continue;
        const source = switch (at) {
            .project, .user => try read_file(arena, io, roots, name, at),
            .bundled => try read_bundled(arena, io, name),
        };
        if (source) |found| return .{ .ok = found };
    }
    return .not_found;
}

fn read_bundled(arena: Allocator, io: std.Io, name: []const u8) error{OutOfMemory}!?Source {
    const entry = bundled.lookup(name) orelse return null;
    const roots: Roots = .{ .project = "", .home = "" };
    return .{
        .name = entry.name,
        .tier = .bundled,
        .path = try arena.print("{s}" ++ project_workflows.WORKFLOW_ZON_EXT, .{entry.name}),
        .text = entry.source,
        .checked = try check(arena, io, roots, .bundled, .zon, entry.source),
    };
}

fn read_file(
    arena: Allocator,
    io: std.Io,
    roots: Roots,
    name: []const u8,
    tier: Tier,
) error{OutOfMemory}!?Source {
    const root = roots.of(tier);
    if (root.len == 0) return null;
    const resolved = switch (tier) {
        .project => try project_workflows.resolve_project_workflow_path(arena, io, root, name),
        .user => try project_workflows.resolve_user_workflow_path(arena, io, root, name),
        .bundled => unreachable,
    };
    var source: Source = .{
        .name = name,
        .tier = tier,
        .path = project_workflows.WORKFLOWS_REL_DIR,
        .checked = .{ .faults = &.{} },
    };
    const target = switch (resolved) {
        .ok => |target| target,
        .not_found => return null,
        .refused => |refusal| {
            source.checked = try fault(arena, refusal.detail);
            return source;
        },
    };
    source.format = switch (target.format) {
        .zon => .zon,
        .lua => .lua,
    };
    source.path = try arena.print(PROJECT_PREFIX ++ "{s}{s}", .{ name, extension(source.format) });
    const limit: std.Io.Limit = .limited(run_module.WORKFLOW_CODE_MAX + 1);
    const cwd = std.Io.Dir.cwd();
    source.text = cwd.readFileAlloc(io, target.real_target, arena, limit) catch |err| {
        source.checked = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => try fault(arena, SOURCE_TOO_LARGE),
            else => |failure| try fault(
                arena,
                try arena.print("cannot read the file: {t}", .{failure}),
            ),
        };
        return source;
    };
    source.checked = try check(arena, io, roots, tier, source.format, source.text);
    return source;
}

/// Checks and compiles `text` as a workflow of `tier`: its folder has the `callbacks` file.
pub fn check(
    arena: Allocator,
    io: std.Io,
    roots: Roots,
    tier: Tier,
    format: Format,
    text: []const u8,
) error{OutOfMemory}!Checked {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return fault(arena, "the source is empty");
    if (text.len > run_module.WORKFLOW_CODE_MAX) return fault(arena, SOURCE_TOO_LARGE);
    switch (format) {
        .lua => {
            const why = try project_workflows.validate_lua_syntax(arena, text);
            return if (why) |detail| fault(arena, detail) else .{ .lua = text };
        },
        .zon => {},
    }
    var callbacks: ?[]const u8 = null;
    if (try zon_workflow.peek_callbacks_path(arena, text)) |file| {
        const root = roots.of(tier);
        if (root.len == 0) return field_fault(
            arena,
            "callbacks",
            "this tier has no folder for a callbacks file",
        );
        const folder = try std.fs.path.join(
            arena,
            &.{ root, project_workflows.WORKFLOWS_REL_DIR },
        );
        switch (try project_workflows.read_callbacks(arena, io, folder, file)) {
            .ok => |code| callbacks = code,
            .refused => |refusal| return field_fault(arena, "callbacks", refusal.detail),
        }
    }
    switch (try zon_workflow.check_source(arena, text, "workflow.zon", callbacks)) {
        .ok => |valid| return .{ .zon = .{ .spec = valid.spec, .code = valid.code } },
        .invalid => |found| {
            assert(found.len > 0);
            const faults = try arena.alloc(Diagnostic, found.len);
            for (faults, found) |*out, item| out.* = .{
                .line = item.line,
                .col = item.col,
                .field = item.field,
                .message = item.message,
            };
            return .{ .faults = faults };
        },
    }
}

/// Checks `text`, then writes it to the file of `name` in `tier`. A refusal changes no file.
pub fn save(
    arena: Allocator,
    io: std.Io,
    roots: Roots,
    name: []const u8,
    tier: Tier,
    text: []const u8,
) error{OutOfMemory}!Saved {
    if (tier == .bundled) return .{
        .refused = "a bundled workflow is read-only: save it in the project or user tier",
    };
    if (project_workflows.validate_name(name)) |kind|
        return .{ .refused = try project_workflows.name_refusal_detail(arena, kind, name) };
    const root = roots.of(tier);
    if (root.len == 0) return .{ .refused = "the host has no folder for this tier" };
    switch (try check(arena, io, roots, tier, .zon, text)) {
        .zon => {},
        .lua => unreachable,
        .faults => |faults| return .{ .faults = faults },
    }
    write_file(arena, io, root, name, text) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.OutsideRoot => .{ .refused = "the workflows folder is outside its root" },
        error.LuaExists => .{ .refused = try arena.print(
            "{s}{s} has this name: two files with one name cannot start",
            .{ name, project_workflows.WORKFLOW_EXT },
        ) },
        else => |failure| .{ .refused = try arena.print(
            "cannot write the workflow: {t}",
            .{failure},
        ) },
    };
    return .{ .ok = try arena.print(
        PROJECT_PREFIX ++ "{s}" ++ project_workflows.WORKFLOW_ZON_EXT,
        .{name},
    ) };
}

const FolderError = Allocator.Error || std.Io.Dir.CreateDirError ||
    std.Io.Dir.RealPathFileAllocError || std.Io.Dir.OpenError || std.Io.Dir.AccessError;
const WriteError = FolderError || write_target.WriteError || error{ OutsideRoot, LuaExists };

fn write_file(
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    name: []const u8,
    text: []const u8,
) WriteError!void {
    const cwd = std.Io.Dir.cwd();
    const real_root = try cwd.realPathFileAlloc(io, root, arena);
    var folder: []const u8 = real_root;
    // Each part is checked before the next one is made: a link cannot move a write out.
    var parts = std.mem.splitScalar(u8, project_workflows.WORKFLOWS_REL_DIR, '/');
    while (parts.next()) |part| {
        const next = try std.fs.path.join(arena, &.{ folder, part });
        cwd.createDir(io, next, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |failure| return failure,
        };
        folder = try cwd.realPathFileAlloc(io, next, arena);
        if (!project_workflows.is_strictly_inside(folder, real_root)) return error.OutsideRoot;
    }
    var dir = try cwd.openDir(io, folder, .{});
    defer dir.close(io);
    const lua = try arena.print("{s}" ++ project_workflows.WORKFLOW_EXT, .{name});
    if (dir.access(io, lua, .{})) |_| return error.LuaExists else |err| switch (err) {
        error.FileNotFound => {},
        else => |failure| return failure,
    }
    const leaf = try arena.print("{s}" ++ project_workflows.WORKFLOW_ZON_EXT, .{name});
    try write_target.write_atomic_in(io, dir, leaf, text);
}

/// The tier of the file that a run started from, and its path in that tier.
pub const Place = struct {
    tier: Tier,
    path: []const u8,

    /// Reads what `Source.run_path` wrote; null: the run started from an inline source.
    pub fn of(run_path: []const u8) ?Place {
        if (std.mem.cutPrefix(u8, run_path, BUNDLED_PREFIX)) |file|
            return .{ .tier = .bundled, .path = file };
        if (std.mem.startsWith(u8, run_path, USER_PREFIX))
            return .{ .tier = .user, .path = run_path[HOME_PREFIX.len..] };
        if (std.mem.startsWith(u8, run_path, PROJECT_PREFIX))
            return .{ .tier = .project, .path = run_path };
        return null;
    }
};

/// One line for each fault: `LINE:COL FIELD: MESSAGE`, with no empty part.
pub fn faults_text(arena: Allocator, faults: []const Diagnostic) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write_faults(&out.writer, faults) catch return error.OutOfMemory;
    return out.written();
}

fn write_faults(w: *std.Io.Writer, faults: []const Diagnostic) std.Io.Writer.Error!void {
    for (faults, 0..) |item, index| {
        if (index > 0) try w.writeByte('\n');
        if (item.line > 0) try w.print("{d}:{d} ", .{ item.line, item.col });
        if (item.field.len > 0) try w.print("{s}: ", .{item.field});
        try w.writeAll(item.message);
    }
}

fn fault(arena: Allocator, message: []const u8) error{OutOfMemory}!Checked {
    return field_fault(arena, "", message);
}

fn field_fault(
    arena: Allocator,
    field: []const u8,
    message: []const u8,
) error{OutOfMemory}!Checked {
    const faults = try arena.dupe(Diagnostic, &.{.{ .field = field, .message = message }});
    return .{ .faults = faults };
}

fn extension(format: Format) []const u8 {
    return switch (format) {
        .zon => project_workflows.WORKFLOW_ZON_EXT,
        .lua => project_workflows.WORKFLOW_EXT,
    };
}

const VALID =
    \\.{
    \\    .description = "One review",
    \\    .tags = .{"review"},
    \\    .inputs = .{.{ .name = "task", .required = true }},
    \\    .stages = .{
    \\        .{ .id = "read", .kind = .agent, .role = .review, .task = "Read {{task}}" },
    \\    },
    \\}
;

const Folders = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    roots: Roots,

    fn init(folders: *Folders) !void {
        folders.tmp = testing.tmpDir(.{});
        errdefer folders.tmp.cleanup();
        folders.arena_state = .init(testing.allocator);
        errdefer folders.arena_state.deinit();
        const arena = folders.arena_state.allocator();
        const io = testing.io;
        const base = try folders.tmp.dir.realPathFileAlloc(io, ".", arena);
        try folders.tmp.dir.createDirPath(io, "project");
        try folders.tmp.dir.createDirPath(io, "home");
        folders.roots = .{
            .project = try std.fs.path.join(arena, &.{ base, "project" }),
            .home = try std.fs.path.join(arena, &.{ base, "home" }),
        };
    }

    fn deinit(folders: *Folders) void {
        folders.arena_state.deinit();
        folders.tmp.cleanup();
        folders.* = undefined;
    }

    fn write(folders: *Folders, path: []const u8, text: []const u8) !void {
        const io = testing.io;
        try folders.tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try folders.tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    }
};

test "workflow library: save writes a file that read and the catalog give back" {
    var folders: Folders = undefined;
    try folders.init();
    defer folders.deinit();
    const arena = folders.arena_state.allocator();
    const io = testing.io;
    for ([_]Tier{ .project, .user }) |tier| {
        const saved = try save(arena, io, folders.roots, "mine", tier, VALID);
        try testing.expectEqualStrings(".ymir/workflows/mine.zon", saved.ok);
        const source = (try read(arena, io, folders.roots, "mine", tier)).ok;
        try testing.expectEqual(tier, source.tier);
        try testing.expectEqualStrings(VALID, source.text);
        try testing.expectEqualStrings("read", source.checked.zon.spec.stages[0].id);
    }
    const winner = (try read(arena, io, folders.roots, "mine", null)).ok;
    try testing.expectEqual(Tier.project, winner.tier);
    for (try catalog(arena, io, folders.roots)) |entry| {
        if (!std.mem.eql(u8, entry.name, "mine")) continue;
        try testing.expectEqual(Tier.project, entry.tier);
        try testing.expectEqualStrings("One review", entry.description);
        try testing.expectEqualStrings("review", entry.tags[0]);
        try testing.expect(entry.inputs[0].required);
        try testing.expectEqualStrings("read (agent)", entry.stages_summary);
        try testing.expectEqual(null, entry.parse_error);
        break;
    } else return error.NotListed;
}

test "workflow library: the path of a run row gives the tier and the path back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const path = PROJECT_PREFIX ++ "ship.zon";
    for (std.enums.values(Tier)) |tier| {
        const source: Source = .{
            .name = "ship",
            .tier = tier,
            .path = path,
            .checked = .{ .lua = "" },
        };
        const place = Place.of(try source.run_path(arena_state.allocator())) orelse
            return error.NoPlace;
        try testing.expectEqual(tier, place.tier);
        try testing.expectEqualStrings(path, place.path);
    }
    try testing.expectEqual(null, Place.of(""));
}

test "workflow library: save refuses the bundled tier, unsafe names and a broken source" {
    var folders: Folders = undefined;
    try folders.init();
    defer folders.deinit();
    const arena = folders.arena_state.allocator();
    const io = testing.io;
    const roots = folders.roots;
    try testing.expectEqualStrings(
        "a bundled workflow is read-only: save it in the project or user tier",
        (try save(arena, io, roots, "lane", .bundled, VALID)).refused,
    );
    for ([_][]const u8{ "../out", "..", "a/b", "a\\b", "/tmp/x", "", "a.zon" }) |name| {
        try testing.expect(try save(arena, io, roots, name, .project, VALID) == .refused);
        try testing.expect(try save(arena, io, roots, name, .user, VALID) == .refused);
    }
    const broken = try save(arena, io, roots, "mine", .project, ".{ .stages = .{ } }");
    try testing.expect(broken.faults.len > 0);
    // No refusal made a folder.
    const project = folders.tmp.dir.access(io, "project/.ymir", .{});
    try testing.expectError(error.FileNotFound, project);
    const home = folders.tmp.dir.access(io, "home/.ymir", .{});
    try testing.expectError(error.FileNotFound, home);
}

test "workflow library: save refuses a linked folder and a Lua file of the same name" {
    // skip: requires POSIX (a symlink needs a privilege on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var folders: Folders = undefined;
    try folders.init();
    defer folders.deinit();
    const arena = folders.arena_state.allocator();
    const io = testing.io;
    try folders.write("home/.ymir/workflows/mine.lua", "return 1");
    const double = try save(arena, io, folders.roots, "mine", .user, VALID);
    try testing.expectEqualStrings(
        "mine.lua has this name: two files with one name cannot start",
        double.refused,
    );
    try folders.tmp.dir.createDirPath(io, "outside");
    try folders.tmp.dir.symLink(io, "../outside", "project/.ymir", .{ .is_directory = true });
    const linked = try save(arena, io, folders.roots, "mine", .project, VALID);
    try testing.expectEqualStrings("the workflows folder is outside its root", linked.refused);
    const moved = folders.tmp.dir.access(io, "outside/workflows", .{});
    try testing.expectError(error.FileNotFound, moved);
}

test "workflow library: a broken file stays in the catalog and hides the bundled one" {
    var folders: Folders = undefined;
    try folders.init();
    defer folders.deinit();
    const arena = folders.arena_state.allocator();
    const io = testing.io;
    const name = bundled.ENTRIES[0].name;
    const path = try arena.print("project/.ymir/workflows/{s}.zon", .{name});
    try folders.write(path, ".{\n    .stages = 7,\n}");
    var broken: u32 = 0;
    var listed: u32 = 0;
    for (try catalog(arena, io, folders.roots)) |entry| {
        listed += 1;
        const why = entry.parse_error orelse continue;
        broken += 1;
        try testing.expectEqualStrings(name, entry.name);
        try testing.expectEqual(Tier.project, entry.tier);
        try testing.expect(std.mem.startsWith(u8, why, "2:"));
    }
    try testing.expectEqual(1, broken);
    try testing.expectEqual(bundled.ENTRIES.len, listed);
    const source = (try read(arena, io, folders.roots, name, null)).ok;
    try testing.expectEqual(2, source.checked.faults[0].line);
    const original = (try read(arena, io, folders.roots, name, .bundled)).ok;
    try testing.expect(original.checked == .zon);
}
