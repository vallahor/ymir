//! Project identity: the root of the project a folder belongs to and its id.
//!
//! The root follows `paths.project_root`. The id is not a path hash:
//! `<root>/.ymir/local/project.json`
//! holds `{"id": "<128 random bits, hex>", "version": 1}`, made once, so the id survives a move or
//! a rename of the project. The file is written under a temporary name and linked into place; a
//! link never replaces a file that another process made first.

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("paths.zig");

pub const FILE = "project.json";
pub const FILE_VERSION = 1;
/// Hex digits of the 128-bit id.
pub const ID_LEN = 32;
const FILE_BYTES_MAX = 4096;

pub const Error = error{
    /// The folder is not absolute or does not exist.
    NotFound,
    /// Git has no working tree here, so the folder cannot own project state.
    NoWorkTree,
    /// `create` is false and the project has no project.json yet.
    NoId,
    /// project.json exists but is not a valid version 1 file; it is never overwritten.
    BadFile,
    /// The project folder is read-only: no state can be made in it.
    ReadOnly,
    /// project.json could not be written.
    Io,
    /// A test build resolved the live project folder without an injected fake.
    RealUserStateInTest,
    OutOfMemory,
};

pub const Resolved = struct {
    root: []u8,
    id: [ID_LEN]u8,

    pub fn deinit(resolved: *Resolved, gpa: std.mem.Allocator) void {
        gpa.free(resolved.root);
        resolved.* = undefined;
    }
};

/// The project of `folder` (absolute): its root (links resolved) and its id. `create` makes
/// project.json when it is missing.
pub fn resolve(
    gpa: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
    create: bool,
) Error!Resolved {
    if (!paths.is_absolute(.native, folder)) return error.NotFound;
    const real = paths.real_path(gpa, io, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotFound,
    };
    defer gpa.free(real);
    try require_work_tree_or_folder(gpa, io, real);
    const probe_state: paths.FileSystemProbe = .{ .io = io };
    const root = paths.project_root(
        gpa,
        .native,
        real,
        probe_state.probe(),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RealUserStateInTest => return error.RealUserStateInTest,
        else => return error.NotFound,
    };
    errdefer gpa.free(root);
    var resolved: Resolved = .{ .root = root, .id = undefined };
    if (try read_id(gpa, io, root, &resolved.id)) return resolved;
    if (!create) return error.NoId;
    try make_id(gpa, io, root, &resolved.id);
    return resolved;
}

/// The id of `root`, a project root: read from its project.json, else made with the local
/// folder's .gitignore, as `resolve` with `create` does for a folder in the project.
pub fn ensure_id(gpa: std.mem.Allocator, io: std.Io, root: []const u8) Error![ID_LEN]u8 {
    try require_work_tree_or_folder(gpa, io, root);
    var id: [ID_LEN]u8 = undefined;
    if (try read_id(gpa, io, root, &id)) return id;
    try make_id(gpa, io, root, &id);
    return id;
}

const WorkTreeError = error{ NoWorkTree, NotFound, Io, OutOfMemory };

/// Check that `folder` can own project state. Ordinary folders need no Git worktree.
pub fn require_work_tree_or_folder(
    gpa: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
) WorkTreeError!void {
    const dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch return error.NotFound;
    defer dir.close(io);
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const git = if (@import("builtin").os.tag == .windows) "git.exe" else "/usr/bin/git";
    const result = std.process.run(arena, io, .{
        .argv = &.{ git, "rev-parse", "--is-inside-git-dir", "--is-inside-work-tree" },
        .cwd = .{ .dir = dir },
        .environ_map = &env,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.FileNotFound => return, // Folders can still be used when Git is not installed.
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Io,
    };
    if (result.term != .exited) return error.Io;
    if (result.term.exited != 0) return; // Git does not recognize the folder as a repository.
    const inside_git, const inside_work = std.mem.cutScalar(u8, result.stdout, '\n') orelse
        return error.Io;
    const Answer = enum { true, false };
    const git_dir = std.meta.stringToEnum(Answer, std.mem.trimEnd(u8, inside_git, "\r")) orelse
        return error.Io;
    const work_tree = std.meta.stringToEnum(Answer, std.mem.trimEnd(u8, inside_work, "\r\n")) orelse
        return error.Io;
    if (git_dir == .true) {
        if (work_tree == .false) return error.NoWorkTree;
    }
}

pub const TreeRootError = error{ OutOfMemory, NoTreeRoot };

/// The canonical working-tree root of `folder`, in `arena`.
pub fn tree_root(
    arena: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
) TreeRootError![]const u8 {
    const dir = std.Io.Dir.cwd().openDir(io, folder, .{}) catch return error.NoTreeRoot;
    defer dir.close(io);
    // Both Git probes and the non-Git fallback refer to this open directory, not the symlink.
    if ((try git_path(arena, io, dir, "--git-dir")) == null) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.realPath(io, &buffer) catch return error.NoTreeRoot;
        return paths.display_path(arena, .native, buffer[0..len]) catch return error.NoTreeRoot;
    }
    const top = (try git_path(arena, io, dir, "--show-toplevel")) orelse return error.NoTreeRoot;
    if (!std.fs.path.isAbsolute(top)) return error.NoTreeRoot;
    const root = paths.real_path(arena, io, top) catch return error.NoTreeRoot;
    // Git's toplevel can name another folder (`core.worktree`): that tree is not this one.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(io, &buffer) catch return error.NoTreeRoot;
    const opened = paths.display_path(arena, .native, buffer[0..len]) catch return error.NoTreeRoot;
    if (!holds(root, opened)) return error.NoTreeRoot;
    return root;
}

/// Is `path` the folder `root` or a folder below it?
fn holds(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    return std.mem.endsWith(u8, root, std.fs.path.sep_str) or std.fs.path.isSep(path[root.len]);
}

fn git_path(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    option: []const u8,
) TreeRootError!?[]const u8 {
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    // In particular, an inherited GIT_DIR must not choose a different worktree.
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const git = if (builtin.os.tag == .windows) "git.exe" else "/usr/bin/git";
    const result = std.process.run(arena, io, .{
        .argv = &.{ git, "rev-parse", option },
        .cwd = .{ .dir = dir },
        .environ_map = &env,
        .stdout_limit = .limited(std.fs.max_path_bytes + 2),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoTreeRoot,
    };
    if (result.term != .exited) return error.NoTreeRoot;
    if (result.term.exited != 0) return null;
    // Strip Git's terminator, not whitespace in the directory's own name.
    return std.mem.cutSuffix(u8, result.stdout, "\n") orelse result.stdout;
}

pub fn valid_id(id: []const u8) bool {
    if (id.len != ID_LEN) return false;
    for (id) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub const RootError = error{
    /// The home folder itself.
    HomeFolder,
    /// ymir's state folder or a folder in it.
    StateFolder,
};

/// Fails when `root` (a real path) must not be a project. HOME itself would make a project of
/// all the user's files; the state folder or a folder in it would put sessions in the state
/// folder. `home` and `state` are real paths or empty.
pub fn check_root(root: []const u8, home: []const u8, state: []const u8) RootError!void {
    if (home.len > 0 and paths.equal(.native, root, home)) return error.HomeFolder;
    if (state.len > 0 and (paths.equal(.native, root, state) or
        paths.is_inside(.native, root, state)))
    {
        return error.StateFolder;
    }
}

fn file_path(gpa: std.mem.Allocator, root: []const u8) Error![]u8 {
    return paths.join(
        gpa,
        .native,
        &.{ root, paths.STATE_FOLDER, "local", FILE },
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotFound,
    };
}

/// True when root's project.json holds a valid id (copied to `out`); false when there is none.
fn read_id(gpa: std.mem.Allocator, io: std.Io, root: []const u8, out: *[ID_LEN]u8) Error!bool {
    const path = try file_path(gpa, root);
    defer gpa.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        gpa,
        .limited(FILE_BYTES_MAX),
    ) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadFile,
    };
    defer gpa.free(data);
    const File = struct { id: []const u8, version: i64 };
    const parsed = std.json.parseFromSlice(
        File,
        gpa,
        data,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadFile,
    };
    defer parsed.deinit();
    if (parsed.value.version != FILE_VERSION or !valid_id(parsed.value.id)) return error.BadFile;
    @memcpy(out, parsed.value.id);
    return true;
}

fn make_id(gpa: std.mem.Allocator, io: std.Io, root: []const u8, out: *[ID_LEN]u8) Error!void {
    var raw: [ID_LEN / 2]u8 = undefined;
    io.random(&raw);
    out.* = std.fmt.bytesToHex(raw, .lower);
    const dir_path = paths.join(
        gpa,
        .native,
        &.{ root, paths.STATE_FOLDER, "local" },
    ) catch return error.Io;
    defer gpa.free(dir_path);
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir_path) catch |err| switch (err) {
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        => return error.ReadOnly,
        else => return error.Io,
    };
    var dir = cwd.openDir(io, dir_path, .{}) catch return error.Io;
    defer dir.close(io);
    // Sessions, databases and worktrees stay out of the user's git status.
    dir.writeFile(
        io,
        .{ .sub_path = ".gitignore", .data = "*\n" },
    ) catch |err| std.log.debug("project: .gitignore: {t}", .{err});
    var name_buffer: [64]u8 = undefined;
    const temp_name = std.mem.print(
        &name_buffer,
        ".{s}.{x}.tmp",
        .{ FILE, std.mem.readInt(u64, raw[0..8], .little) },
    ) catch unreachable;
    var body_buffer: [80]u8 = undefined;
    const body = std.mem.print(
        &body_buffer,
        "{{\"id\": \"{s}\", \"version\": {d}}}\n",
        .{ out, FILE_VERSION },
    ) catch unreachable;
    dir.writeFile(io, .{ .sub_path = temp_name, .data = body }) catch return error.Io;
    var renamed = false;
    defer if (!renamed) dir.deleteFile(io, temp_name) catch |err| std.log.debug(
        "project: temp file: {t}",
        .{err},
    );
    // The Windows Io backend does not implement hard links. A non-replacing rename
    // preserves the same atomic publication and the first writer still wins.
    const publish = switch (builtin.os.tag) {
        .windows => dir.renamePreserve(temp_name, dir, FILE, io),
        else => dir.hardLink(temp_name, dir, FILE, io, .{}),
    };
    publish catch |err| switch (err) {
        // Another process made it first: its id wins.
        error.PathAlreadyExists => {
            if (try read_id(gpa, io, root, out)) return;
            return error.BadFile;
        },
        else => return error.Io,
    };
    renamed = builtin.os.tag == .windows;
}

const testing = std.testing;

test "project: the id is made once and read again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A .git entry makes the temporary folder the project root, not the repository around it.
    try tmp.dir.createDirPath(testing.io, ".git");
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    try testing.expectError(error.NoId, resolve(testing.allocator, testing.io, folder, false));
    var first = try resolve(testing.allocator, testing.io, folder, true);
    defer first.deinit(testing.allocator);
    try testing.expect(valid_id(&first.id));
    var second = try resolve(testing.allocator, testing.io, folder, false);
    defer second.deinit(testing.allocator);
    try testing.expectEqualStrings(&first.id, &second.id);
    try testing.expectEqualStrings(first.root, second.root);
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = ".ymir/local/project.json", .data = "{\"id\":\"x\",\"version\":1}" },
    );
    try testing.expectError(error.BadFile, resolve(testing.allocator, testing.io, folder, true));
    try testing.expectError(
        error.NotFound,
        resolve(testing.allocator, testing.io, "relative", true),
    );
}

// reference: src/project/project_test.odin:102 (bare repository assertions)
test "project: a bare repository has no project state" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Bound a marker-only fallback to this fixture even when the test runs inside Git.
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.createDirPath(io, "bare.git");
    const bare = try tmp.dir.realPathFileAlloc(io, "bare.git", gpa);
    defer gpa.free(bare);
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const git = try std.process.run(arena, io, .{
        .argv = &.{ "/usr/bin/git", "init", "-q", "--bare" },
        .cwd = .{ .path = bare },
        .environ_map = &env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, git.term);
    try testing.expectError(error.NoWorkTree, resolve(arena, io, bare, true));
    try testing.expectError(error.NoWorkTree, resolve(arena, io, bare, false));
    try testing.expectError(error.NoTreeRoot, tree_root(arena, io, bare));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "bare.git/.ymir", .{}));
}

test "project: home and the state folder are refused" {
    try testing.expectError(error.HomeFolder, check_root("/h", "/h", "/h/.ymir"));
    try testing.expectError(error.StateFolder, check_root("/h/.ymir", "/h", "/h/.ymir"));
    try testing.expectError(error.StateFolder, check_root("/h/.ymir/x", "/h", "/h/.ymir"));
    try check_root("/h/code", "/h", "/h/.ymir");
}

test "project: test build refuses resolving the live project folder" {
    const gpa = testing.allocator;
    const io = testing.io;
    const live_cwd = try paths.real_path(gpa, io, ".");
    defer gpa.free(live_cwd);
    try testing.expectError(error.RealUserStateInTest, resolve(gpa, io, live_cwd, false));
}
