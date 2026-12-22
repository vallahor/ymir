//! Paths of the server: the user's folders, the global state root, the project's state folder,
//! temporary folders, lexical normal form, comparison and the project root rule.
//!
//! The functions take the operating system, the environment and a file system probe as
//! arguments, so tests run the rules of all three systems with no real HOME. Only the
//! `native_*` functions and `real_path` touch the running system.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const shared = @import("state_paths");
pub const Os = shared.Os;
pub const PATH_BYTES_MAX = shared.PATH_BYTES_MAX;
pub const COMPONENTS_MAX = shared.COMPONENTS_MAX;
pub const STATE_FOLDER = shared.STATE_FOLDER;
pub const SETTINGS_FILE = shared.SETTINGS_FILE;
pub const STATE_ENV = shared.STATE_ENV;
/// The JSON object `{"db": PATH}` that names the user's ymir.db to a runner.
pub const STATE_DB_ENV = "YMIR_STATE_DB";
pub const Error = shared.Error;
pub const is_absolute = shared.is_absolute;
pub const normalize = shared.normalize;
pub const absolute = shared.absolute;
pub const join = shared.join;
pub const Folders = shared.Folders;
pub const folders_from_env = shared.folders_from_env;
pub const account_home = shared.account_home;
pub const native_folders = shared.native_folders;
pub const free_folders = shared.free_folders;
pub const state_override = shared.state_override;
pub const StateLayout = shared.StateLayout;
pub const state_layout = shared.state_layout;
pub const temp_folder = shared.temp_folder;
const is_separator = shared.is_separator;
const share_trimmed_len = shared.share_trimmed_len;

/// The folder that holds `path` (normal form); null for the root.
pub fn parent(os: Os, path: []const u8) ?[]const u8 {
    assert(is_absolute(os, path));
    if (os != .windows) return std.fs.path.dirnamePosix(path);
    const folder = std.fs.path.dirnameWindows(path) orelse return null;
    return folder[0..share_trimmed_len(folder)];
}

fn fold(os: Os, c: u8) u8 {
    if (os == .windows and c == '/') return '\\';
    return if (os.case_insensitive()) std.ascii.toLower(c) else c;
}

/// Two paths in normal form name the same place. macOS and Windows compare ASCII letters
/// without case (ordinal, never a locale compare); Linux compares bytes. Names with non-ASCII
/// letters that differ in case compare unequal: `real_path` gives the stored spelling of an
/// existing file, so compare its results when the file exists.
pub fn equal(os: Os, a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (fold(os, x) != fold(os, y)) return false;
    }
    return true;
}

/// `path` is `folder` or inside it (both in normal form).
pub fn is_inside(os: Os, path: []const u8, folder: []const u8) bool {
    if (path.len < folder.len) return false;
    if (!equal(os, path[0..folder.len], folder)) return false;
    if (path.len == folder.len) return true;
    if (folder.len > 0 and is_separator(os, folder[folder.len - 1])) return true;
    return is_separator(os, path[folder.len]);
}

/// The project's files under its root (13-state-layout section 2).
pub const ProjectFile = enum {
    /// `<root>/.ymir`: committed configuration.
    config,
    /// `<root>/.ymir/settings.json`: the shared settings layer.
    shared_settings,
    /// `<root>/.ymir/local`: the project's state, ignored by git.
    state,
    /// `<root>/.ymir/local/settings.json`: the local settings layer.
    local_settings,
    /// `<root>/.ymir/local/project.db`.
    project_db,
};

pub fn project_file(
    gpa: std.mem.Allocator,
    os: Os,
    root: []const u8,
    which: ProjectFile,
) Error![]u8 {
    const parts: []const []const u8 = switch (which) {
        .config => &.{ root, STATE_FOLDER },
        .shared_settings => &.{ root, STATE_FOLDER, SETTINGS_FILE },
        .state => &.{ root, STATE_FOLDER, "local" },
        .local_settings => &.{ root, STATE_FOLDER, "local", SETTINGS_FILE },
        .project_db => &.{ root, STATE_FOLDER, "local", "project.db" },
    };
    return join(gpa, os, parts);
}

/// The folders of one session or one run under the project's state folder.
pub const RunFile = enum {
    /// `.ymir/local/sessions/<id>`
    session,
    /// `.ymir/local/sessions/<id>/settings.json`: the session settings layer.
    session_settings,
    /// `.ymir/local/runs/<id>`: a subagent run's durable results.
    run,
    /// `.ymir/local/tmp/<id>`: a run's scratch (stays on disk until cleanup consumes
    /// `created_path`).
    scratch,
    /// `.ymir/local/worktrees/<id>`: a run's git worktree.
    worktree,
};

pub fn run_file(
    gpa: std.mem.Allocator,
    os: Os,
    root: []const u8,
    which: RunFile,
    id: []const u8,
) Error![]u8 {
    switch (which) {
        .session, .session_settings => if (!@import(
            "../wire/ids.zig",
        ).valid_session_id(id)) return error.BadName,
        .run, .scratch, .worktree => {},
    }
    if (id.len == 0 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.BadName;
    for (id) |c| {
        if (is_separator(os, c) or c == '\\' or c == 0) return error.BadName;
    }
    const local = &[_][]const u8{ root, STATE_FOLDER, "local" };
    return switch (which) {
        .session => join(gpa, os, local ++ &[_][]const u8{ "sessions", id }),
        .session_settings => join(gpa, os, local ++
            &[_][]const u8{ "sessions", id, SETTINGS_FILE }),
        .run => join(gpa, os, local ++ &[_][]const u8{ "runs", id }),
        .scratch => join(gpa, os, local ++ &[_][]const u8{ "tmp", id }),
        .worktree => join(gpa, os, local ++ &[_][]const u8{ "worktrees", id }),
    };
}

/// Answers whether an entry (file or folder) exists at an absolute path.
pub const Probe = struct {
    context: *const anyopaque,
    exists_fn: *const fn (context: *const anyopaque, path: []const u8) bool,

    pub fn exists(probe: Probe, path: []const u8) bool {
        return probe.exists_fn(probe.context, path);
    }
};

/// The probe of the real file system.
pub const FileSystemProbe = struct {
    io: std.Io,

    pub fn probe(file_system: *const FileSystemProbe) Probe {
        return .{ .context = file_system, .exists_fn = exists };
    }

    fn exists(context: *const anyopaque, path: []const u8) bool {
        const file_system: *const FileSystemProbe = @ptrCast(@alignCast(context));
        std.Io.Dir.cwd().access(file_system.io, path, .{}) catch return false;
        return true;
    }
};

/// The project root of a working folder (absolute, normal form): the first folder at or above
/// it that holds a `.git` entry (a folder, or the file of a git worktree); with none up to the
/// volume root, the working folder itself.
pub fn project_root(
    gpa: std.mem.Allocator,
    os: Os,
    working_folder: []const u8,
    probe: Probe,
) Error![]u8 {
    assert(is_absolute(os, working_folder));
    const candidate_buffer = try gpa.alloc(u8, working_folder.len + 5);
    defer gpa.free(candidate_buffer);
    const chosen: []const u8 = blk: {
        var folder: []const u8 = working_folder;
        var steps: u32 = 0;
        while (steps <= COMPONENTS_MAX) : (steps += 1) {
            const ends_with_separator = is_separator(os, folder[folder.len - 1]);
            var count = folder.len;
            @memcpy(candidate_buffer[0..count], folder);
            if (!ends_with_separator) {
                candidate_buffer[count] = os.separator();
                count += 1;
            }
            @memcpy(candidate_buffer[count..][0..4], ".git");
            count += 4;
            if (probe.exists(candidate_buffer[0..count])) break :blk folder;
            folder = parent(os, folder) orelse break :blk working_folder;
        }
        return error.TooManyComponents;
    };
    const found = try gpa.dupe(u8, chosen);
    errdefer gpa.free(found);
    if (builtin.is_test and os == Os.native and probe.exists_fn == FileSystemProbe.exists) {
        const file_system: *const FileSystemProbe = @ptrCast(@alignCast(probe.context));
        try refuse_live_project_in_test(gpa, file_system.io, found);
    }
    return found;
}

const MAC_DATA_VOLUME = "/System/Volumes/Data";
const GITDIR_BYTES_MAX = PATH_BYTES_MAX + 32;

fn without_data_volume(path: []const u8) []const u8 {
    if (Os.native != .macos) return path;
    const len = MAC_DATA_VOLUME.len;
    if (path.len <= len or path[len] != '/') return path;
    if (!std.ascii.eqlIgnoreCase(path[0..len], MAC_DATA_VOLUME)) return path;
    return path[len..];
}

fn same_native_path(a: []const u8, b: []const u8) bool {
    return equal(.native, without_data_volume(a), without_data_volume(b));
}

fn inside_native_path(path: []const u8, folder: []const u8) bool {
    return is_inside(.native, without_data_volume(path), without_data_volume(folder));
}

fn worktree_main_root(
    gpa: std.mem.Allocator,
    io: std.Io,
    checkout_dir: []const u8,
    git_file: []const u8,
) Error!?[]u8 {
    const content = std.Io.Dir.cwd().readFileAlloc(
        io,
        git_file,
        gpa,
        .limited(GITDIR_BYTES_MAX),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(content);
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    const prefix = "gitdir:";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    const raw = std.mem.trim(u8, trimmed[prefix.len..], " \t\r\n");
    if (raw.len == 0) return null;
    const resolved_gitdir = absolute(gpa, .native, checkout_dir, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(resolved_gitdir);
    const needle = if (Os.native == .windows) "\\.git\\" else "/.git/";
    const idx = std.mem.find(u8, resolved_gitdir, needle) orelse return null;
    if (idx == 0) return null;
    return try gpa.dupe(u8, resolved_gitdir[0..idx]);
}

fn refuse_live_project_in_test(
    gpa: std.mem.Allocator,
    io: std.Io,
    resolved_root: []const u8,
) Error!void {
    const real_target: ?[]u8 = real_path(gpa, io, resolved_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (real_target) |target| gpa.free(target);
    const target = real_target orelse resolved_root;

    const real_home: ?[]u8 = account_home(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (real_home) |home| {
        defer gpa.free(home);
        if (same_native_path(resolved_root, home) or same_native_path(target, home)) {
            return error.RealUserStateInTest;
        }
        const home_state = try join(gpa, .native, &.{ home, STATE_FOLDER });
        defer gpa.free(home_state);
        if (inside_native_path(resolved_root, home_state) or
            inside_native_path(target, home_state))
        {
            return error.RealUserStateInTest;
        }
    }

    const cwd = real_path(gpa, io, ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer gpa.free(cwd);
    var dir: []const u8 = cwd;
    var steps: u32 = 0;
    while (steps <= COMPONENTS_MAX) : (steps += 1) {
        const git_entry = try join(gpa, .native, &.{ dir, ".git" });
        defer gpa.free(git_entry);
        const maybe_stat = std.Io.Dir.cwd().statFile(io, git_entry, .{}) catch null;
        if (maybe_stat) |stat| {
            if (same_native_path(resolved_root, dir) or same_native_path(target, dir)) {
                return error.RealUserStateInTest;
            }
            if (stat.kind == .file) {
                if (try worktree_main_root(gpa, io, dir, git_entry)) |main_root| {
                    defer gpa.free(main_root);
                    if (same_native_path(resolved_root, main_root) or
                        same_native_path(target, main_root))
                    {
                        return error.RealUserStateInTest;
                    }
                }
            }
        }
        dir = parent(.native, dir) orelse return;
    }
    return error.TooManyComponents;
}

/// The path a file tool opens, before any symlink resolution. Relative names start at `root`.
/// Only `~` expands. Bash variable and substitution spellings are literal folder names.
pub fn tool_path(
    arena: std.mem.Allocator,
    root: []const u8,
    home: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, path, " \t\r\n\x0b\x0c");
    if (home.len != 0 and trimmed.len != 0 and trimmed[0] == '~') {
        if (trimmed.len == 1 or trimmed[1] == '/') {
            const expanded = try std.mem.concat(arena, u8, &.{ home, trimmed[1..] });
            return std.fs.path.resolveAlloc(arena, &.{expanded});
        }
    }
    return std.fs.path.resolveAlloc(arena, &.{ root, trimmed });
}

/// Whether `path` has a `..` step. The rules remove such a step by name (`tool_path`), and the
/// system removes it after it follows a link: the two can name different files.
pub fn has_parent_step(path: []const u8) bool {
    var steps = std.mem.tokenizeAny(u8, path, "/\\");
    while (steps.next()) |step| if (std.mem.eql(u8, step, "..")) return true;
    return false;
}

/// The final path of an existing file or folder, links resolved: policy rules and sandbox
/// profiles match this path (macOS: `/var/folders/...` is `/private/var/folders/...`).
pub fn real_path(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, path, gpa);
    defer gpa.free(resolved);
    return display_path(gpa, Os.native, resolved);
}

/// A final path for display and rule matching. Windows: `\\?\C:\x` becomes `C:\x` and
/// `\\?\UNC\server\share` becomes `\\server\share`. Other systems: a copy as it is.
pub fn display_path(gpa: std.mem.Allocator, os: Os, path: []const u8) Error![]u8 {
    if (os == .windows) {
        if (std.mem.startsWith(u8, path, "\\\\?\\UNC\\")) {
            return std.mem.concat(gpa, u8, &.{ "\\\\", path[8..] });
        }
        if (std.mem.startsWith(u8, path, "\\\\?\\")) return gpa.dupe(u8, path[4..]);
    }
    return gpa.dupe(u8, path);
}

const PATH_DIRS_MAX: u32 = 256;

/// Where `program` is: itself when it has a path separator, else the first PATH folder that
/// holds it as a file; null: not installed. Package-local tools such as `node_modules/.bin/tsc`
/// are found only when their directory is on PATH.
pub fn find_program(
    arena: std.mem.Allocator,
    io: std.Io,
    path_env: []const u8,
    program: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    assert(program.len > 0);
    if (std.mem.findScalar(u8, program, '/') != null or
        std.mem.findScalar(u8, program, '\\') != null)
    {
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

fn is_file(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}
const testing = std.testing;

fn expect_normal(os: Os, expected: []const u8, path: []const u8) !void {
    const got = try normalize(testing.allocator, os, path);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "paths: normal form on each system" {
    try expect_normal(.linux, "/", "/");
    try expect_normal(.linux, "/a/b", "//a/./b/");
    try expect_normal(.linux, "/b", "/a/../b");
    try expect_normal(.linux, "/", "/a/../../..");
    try expect_normal(.macos, "/A/b", "/A//b/.");
    try expect_normal(.windows, "C:\\x\\y", "c:/x\\.\\y\\");
    try expect_normal(.windows, "C:\\", "c:\\..\\..");
    try expect_normal(.windows, "\\\\server\\share\\a", "//server/share/a/b/..");
    try expect_normal(.windows, "\\\\server\\share", "\\\\server\\share\\..\\..");
    try testing.expectError(error.NotAbsolute, normalize(testing.allocator, .linux, "a/b"));
    try testing.expectError(error.NotAbsolute, normalize(testing.allocator, .windows, "C:x"));
    try testing.expectError(error.NotAbsolute, normalize(testing.allocator, .windows, "/x"));
}

test "paths: comparison follows the case rule of the system" {
    try testing.expect(equal(.windows, "C:\\x\\File.txt", "c:\\X\\file.TXT"));
    try testing.expect(equal(.macos, "/Users/Me/a", "/users/me/A"));
    try testing.expect(!equal(.linux, "/home/Me", "/home/me"));
    try testing.expect(is_inside(.linux, "/a/b/c", "/a/b"));
    try testing.expect(is_inside(.linux, "/a/b", "/a/b"));
    try testing.expect(!is_inside(.linux, "/a/bc", "/a/b"));
    try testing.expect(is_inside(.linux, "/a", "/"));
    try testing.expect(is_inside(.windows, "C:\\Work\\x", "c:\\work"));
    try testing.expect(!is_inside(.linux, "/A/x", "/a"));
}

test "paths: absolute, join and parent" {
    const gpa = testing.allocator;
    const a = try absolute(gpa, .linux, "/work/repo", "sub/../dir");
    defer gpa.free(a);
    try testing.expectEqualStrings("/work/repo/dir", a);
    const b = try absolute(gpa, .windows, "C:\\work", "x/y");
    defer gpa.free(b);
    try testing.expectEqualStrings("C:\\work\\x\\y", b);
    try testing.expectError(error.NotAbsolute, absolute(gpa, .linux, "rel", "x"));
    try testing.expectEqualStrings("/a", parent(.linux, "/a/b").?);
    try testing.expectEqualStrings("/", parent(.linux, "/a").?);
    try testing.expect(parent(.linux, "/") == null);
    try testing.expectEqualStrings("C:\\", parent(.windows, "C:\\a").?);
    try testing.expect(parent(.windows, "C:\\") == null);
    try testing.expectEqualStrings("\\\\s\\share", parent(.windows, "\\\\s\\share\\a").?);
}

test "paths: the limits and the Windows roots around the std forms" {
    const gpa = testing.allocator;
    var deep: [2 * (COMPONENTS_MAX + 1)]u8 = undefined;
    for (0..COMPONENTS_MAX + 1) |index| deep[2 * index ..][0..2].* = "/a".*;
    try testing.expectError(error.TooManyComponents, normalize(gpa, .linux, &deep));
    const at_limit = try normalize(gpa, .linux, deep[0 .. 2 * COMPONENTS_MAX]);
    defer gpa.free(at_limit);
    try testing.expectEqual(2 * COMPONENTS_MAX, at_limit.len);
    const long = try gpa.alloc(u8, PATH_BYTES_MAX + 1);
    defer gpa.free(long);
    @memset(long, '/');
    try testing.expectError(error.PathTooLong, normalize(gpa, .linux, long));

    // A rooted or drive-relative Windows path is not absolute; a device path is.
    try testing.expect(!is_absolute(.windows, "\\x"));
    try testing.expect(!is_absolute(.windows, "C:x"));
    try testing.expect(is_absolute(.windows, "\\\\?\\C:\\x"));
    // A UNC root has no trailing separator; a bare `\\` stays absolute.
    try expect_normal(.windows, "\\\\server", "\\\\server\\");
    try expect_normal(.windows, "\\\\", "\\\\");
    try testing.expect(parent(.windows, "\\\\s\\share") == null);
    try testing.expectEqualStrings("C:\\a", parent(.windows, "C:\\a\\b").?);
}

fn test_env(pairs: []const [2][]const u8) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(testing.allocator);
    errdefer env.deinit();
    for (pairs) |pair| try env.put(pair[0], pair[1]);
    return env;
}

test "paths: the state layout and its override" {
    const gpa = testing.allocator;
    var env = try test_env(&.{.{ "HOME", "/u/me" }});
    defer env.deinit();
    const folders = try folders_from_env(.linux, &env);
    var unix = try state_layout(gpa, .macos, folders, state_override(null, &env), "/w");
    defer unix.deinit(gpa);
    try testing.expectEqualStrings("/u/me/.ymir", unix.root);
    try testing.expectEqualStrings("/u/me/.ymir/settings.json", unix.settings_file);
    const planner = try unix.file(gpa, .macos, "planner.db");
    defer gpa.free(planner);
    try testing.expectEqualStrings("/u/me/.ymir/planner.db", planner);

    try env.put(STATE_ENV, "dev-state");
    var moved = try state_layout(gpa, .linux, folders, state_override(null, &env), "/w");
    defer moved.deinit(gpa);
    try testing.expectEqualStrings("/w/dev-state", moved.root);
    try testing.expectEqualStrings("/w/dev-state/settings.json", moved.settings_file);
    try testing.expectEqualStrings("/flag", state_override("/flag", &env).?);
    try testing.expectEqualStrings("dev-state", state_override("", &env).?);

    var win_env = try test_env(&.{
        .{ "USERPROFILE", "C:\\Users\\me" },
        .{ "LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local" },
    });
    defer win_env.deinit();
    const win_folders = try folders_from_env(.windows, &win_env);
    var win = try state_layout(gpa, .windows, win_folders, null, "C:\\w");
    defer win.deinit(gpa);
    try testing.expectEqualStrings("C:\\Users\\me\\AppData\\Local\\ymir", win.root);
    try testing.expectEqualStrings("C:\\Users\\me\\.ymir\\settings.json", win.settings_file);

    var empty = try test_env(&.{});
    defer empty.deinit();
    try testing.expectError(error.NoHome, folders_from_env(.linux, &empty));
    try testing.expectError(error.NoHome, folders_from_env(.windows, &empty));
    var relative_home = try test_env(&.{.{ "HOME", "me" }});
    defer relative_home.deinit();
    try testing.expectError(error.NoHome, folders_from_env(.macos, &relative_home));
}

test "paths: temp, project and run folders" {
    const gpa = testing.allocator;
    var env = try test_env(&.{.{ "TMPDIR", "/var/t/" }});
    defer env.deinit();
    const temp = try temp_folder(gpa, .macos, &env, .{ .home = "/u" });
    defer gpa.free(temp);
    try testing.expectEqualStrings("/var/t", temp);
    var none = try test_env(&.{});
    defer none.deinit();
    const fallback = try temp_folder(gpa, .linux, &none, .{ .home = "/u" });
    defer gpa.free(fallback);
    try testing.expectEqualStrings("/tmp", fallback);
    const win_temp = try temp_folder(
        gpa,
        .windows,
        &none,
        .{ .home = "C:\\u", .local_app_data = "C:\\l" },
    );
    defer gpa.free(win_temp);
    try testing.expectEqualStrings("C:\\l\\Temp", win_temp);

    const settings = try project_file(gpa, .linux, "/r", .shared_settings);
    defer gpa.free(settings);
    try testing.expectEqualStrings("/r/.ymir/settings.json", settings);
    const local = try project_file(gpa, .windows, "C:\\r", .local_settings);
    defer gpa.free(local);
    try testing.expectEqualStrings("C:\\r\\.ymir\\local\\settings.json", local);
    const session = try run_file(gpa, .linux, "/r", .session_settings, "s_1");
    defer gpa.free(session);
    try testing.expectEqualStrings("/r/.ymir/local/sessions/s_1/settings.json", session);
    const scratch = try run_file(gpa, .linux, "/r", .scratch, "run9");
    defer gpa.free(scratch);
    try testing.expectEqualStrings("/r/.ymir/local/tmp/run9", scratch);
    try testing.expectError(error.BadName, run_file(gpa, .linux, "/r", .run, ".."));
    try testing.expectError(error.BadName, run_file(gpa, .linux, "/r", .run, "a/b"));
    try testing.expectError(error.BadName, run_file(gpa, .linux, "/r", .run, "a\\b"));
    try testing.expectError(error.BadName, run_file(gpa, .linux, "/r", .run, ""));
}

/// A probe over a fixed list of paths that exist.
const ListProbe = struct {
    os: Os,
    entries: []const []const u8,

    fn probe(list: *const ListProbe) Probe {
        return .{ .context = list, .exists_fn = exists };
    }

    fn exists(context: *const anyopaque, path: []const u8) bool {
        const list: *const ListProbe = @ptrCast(@alignCast(context));
        for (list.entries) |entry| {
            if (equal(list.os, entry, path)) return true;
        }
        return false;
    }
};

fn expect_root(
    os: Os,
    entries: []const []const u8,
    working: []const u8,
    expected: []const u8,
) !void {
    const list: ListProbe = .{ .os = os, .entries = entries };
    const root = try project_root(testing.allocator, os, working, list.probe());
    defer testing.allocator.free(root);
    try testing.expectEqualStrings(expected, root);
}

test "paths: project root rule" {
    // A nested launch folder in a git repository: the repository root.
    try expect_root(.linux, &.{"/w/repo/.git"}, "/w/repo/src/deep", "/w/repo");
    // The launch folder is the root itself.
    try expect_root(.linux, &.{"/w/repo/.git"}, "/w/repo", "/w/repo");
    // A worktree: its `.git` file stops the walk before the main repository.
    try expect_root(
        .linux,
        &.{ "/w/repo/.git", "/w/repo/.ymir/local/worktrees/r1/.git" },
        "/w/repo/.ymir/local/worktrees/r1/x",
        "/w/repo/.ymir/local/worktrees/r1",
    );
    // No git up to the volume root: the working folder.
    try expect_root(.macos, &.{}, "/w/plain/sub", "/w/plain/sub");
    // A `.git` at the volume root.
    try expect_root(.linux, &.{"/.git"}, "/a/b", "/");
    // Windows drive and case.
    try expect_root(.windows, &.{"C:\\Repo\\.GIT"}, "C:\\repo\\src", "C:\\repo");
    try expect_root(.windows, &.{}, "C:\\x", "C:\\x");
    // A launch folder given as a relative path on the command line.
    const working = try absolute(testing.allocator, .linux, "/w", "repo/./src/../src");
    defer testing.allocator.free(working);
    try expect_root(.linux, &.{"/w/repo/.git"}, working, "/w/repo");
}

test "paths: real path and display form" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "a/b");
    const inside = try tmp.dir.realPathFileAlloc(testing.io, "a/b", testing.allocator);
    defer testing.allocator.free(inside);
    const dotted = try join(testing.allocator, Os.native, &.{ inside, "..", "b" });
    defer testing.allocator.free(dotted);
    const resolved = try real_path(testing.allocator, testing.io, dotted);
    defer testing.allocator.free(resolved);
    try testing.expectEqualStrings(inside, resolved);
    const cases = [_][3][]const u8{
        .{ "C:\\x", "\\\\?\\C:\\x", "w" },
        .{ "\\\\s\\x", "\\\\?\\UNC\\s\\x", "w" },
        .{ "/p", "/p", "l" },
    };
    for (cases) |case| {
        const os: Os = if (case[2][0] == 'w') .windows else .linux;
        const shown = try display_path(testing.allocator, os, case[1]);
        defer testing.allocator.free(shown);
        try testing.expectEqualStrings(case[0], shown);
    }
}

test "account home: missing HOME does not change the default POSIX startup rule" {
    // skip: requires POSIX (not supported on Windows).
    if (Os.native == .windows) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoHome, native_folders(testing.allocator, &env));
    const account = try account_home(testing.allocator);
    defer testing.allocator.free(account);
    try testing.expect(is_absolute(.native, account));
}

test "paths: test build refuses real user state folder without an override" {
    const gpa = testing.allocator;
    const real_home = account_home(gpa) catch |err| switch (err) {
        error.NoHome => return error.SkipZigTest, // skip: environment has no OS account record.
        else => |other| return other,
    };
    defer gpa.free(real_home);
    const local_app_data = if (Os.native == .windows) blk: {
        var env = try testing.environ.createMap(gpa);
        defer env.deinit();
        const folders = try native_folders(gpa, &env);
        defer free_folders(gpa, folders);
        break :blk try gpa.dupe(u8, folders.local_app_data);
    } else try gpa.dupe(u8, "");
    defer gpa.free(local_app_data);
    const folders: Folders = .{ .home = real_home, .local_app_data = local_app_data };

    // Without an override, resolving the real account's state layout is refused.
    try testing.expectError(
        error.RealUserStateInTest,
        state_layout(gpa, .native, folders, null, real_home),
    );

    // An explicit override pointing into the real account's .ymir is also refused.
    const real_state = try join(gpa, .native, &.{ real_home, STATE_FOLDER });
    defer gpa.free(real_state);
    try testing.expectError(
        error.RealUserStateInTest,
        state_layout(gpa, .native, folders, real_state, real_home),
    );
    const real_sub = try join(gpa, .native, &.{ real_state, "sub" });
    defer gpa.free(real_sub);
    try testing.expectError(
        error.RealUserStateInTest,
        state_layout(gpa, .native, folders, real_sub, real_home),
    );

    // macOS Data-volume spelling of the real account home is also refused.
    if (Os.native == .macos) {
        const data_home = try std.mem.concat(gpa, u8, &.{ "/System/Volumes/Data", real_home });
        defer gpa.free(data_home);
        try testing.expectError(
            error.RealUserStateInTest,
            state_layout(gpa, .native, .{ .home = data_home }, null, real_home),
        );
    }

    // An override pointing to a private folder succeeds even when folders holds the real home.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const private = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(private);
    var moved = try state_layout(gpa, .native, folders, private, real_home);
    defer moved.deinit(gpa);
    try testing.expectEqualStrings(private, moved.root);
}

test "paths: test build refuses live project folder via FileSystemProbe" {
    const gpa = testing.allocator;
    const io = testing.io;
    const live_cwd = try real_path(gpa, io, ".");
    defer gpa.free(live_cwd);
    const fs_probe: FileSystemProbe = .{ .io = io };

    // Asking the real file system probe for the live repository folder is refused.
    try testing.expectError(
        error.RealUserStateInTest,
        project_root(gpa, .native, live_cwd, fs_probe.probe()),
    );

    // A temporary directory inside the repo without its own .git walks up to the live repo.
    var unbounded = testing.tmpDir(.{});
    defer unbounded.cleanup();
    const unbounded_path = try unbounded.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(unbounded_path);
    try testing.expectError(
        error.RealUserStateInTest,
        project_root(gpa, .native, unbounded_path, fs_probe.probe()),
    );

    // A temporary directory with its own .git boundary succeeds.
    var bounded = testing.tmpDir(.{});
    defer bounded.cleanup();
    try bounded.dir.createDirPath(io, ".git");
    const bounded_path = try bounded.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(bounded_path);
    const found = try project_root(gpa, .native, bounded_path, fs_probe.probe());
    defer gpa.free(found);
    try testing.expectEqualStrings(bounded_path, found);

    // An injected fake probe on the same path succeeds without touching the file system.
    const fake_git = try join(gpa, .native, &.{ live_cwd, ".git" });
    defer gpa.free(fake_git);
    const fake_probe: ListProbe = .{ .os = .native, .entries = &.{fake_git} };
    const fake_root = try project_root(gpa, .native, live_cwd, fake_probe.probe());
    defer gpa.free(fake_root);
    try testing.expectEqualStrings(live_cwd, fake_root);
}

test "paths: a program is found by path and on PATH, a missing one is null" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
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
