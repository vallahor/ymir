//! Paths of the server: the user's folders, the global state root, the project's state folder,
//! temporary folders, lexical normal form, comparison and the project root rule.
//!
//! The functions take the operating system, the environment and a file system probe as
//! arguments, so tests run the rules of all three systems with no real HOME. Only the
//! `native_*` functions and `real_path` touch the running system.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const windows_folders = @import("windows_folders.zig");

pub const Os = enum {
    macos,
    linux,
    windows,

    /// The rules of the system this binary runs on. Other Unix systems take the Linux rules.
    pub const native: Os = switch (builtin.os.tag) {
        .windows => .windows,
        .macos, .ios, .tvos, .watchos, .visionos => .macos,
        else => .linux,
    };

    pub fn separator(os: Os) u8 {
        return if (os == .windows) '\\' else '/';
    }

    /// The default file systems of macOS (APFS) and Windows (NTFS) ignore case in names.
    pub fn case_insensitive(os: Os) bool {
        return os != .linux;
    }
};

/// The longest path the server handles: the NT path limit of 32,767 UTF-16 units, each up to
/// 3 bytes of UTF-8. Unix paths are shorter.
pub const PATH_BYTES_MAX: u32 = 32767 * 3;
/// The most components a path may have; it bounds every walk up the tree.
pub const COMPONENTS_MAX: u32 = 4096;

pub const STATE_FOLDER = ".ymir";
pub const SETTINGS_FILE = "settings.json";
pub const STATE_ENV = "YMIR_STATE_DIR";

pub const Error = error{
    PathTooLong,
    TooManyComponents,
    NotAbsolute,
    /// The environment names no home folder (HOME, or USERPROFILE on Windows).
    NoHome,
    /// Windows: the environment names no local application data folder.
    NoLocalAppData,
    /// A session or run id that is empty, `.`, `..` or holds a separator.
    BadName,
} || std.mem.Allocator.Error;

fn is_separator(os: Os, c: u8) bool {
    return c == '/' or (os == .windows and c == '\\');
}

pub fn is_absolute(os: Os, path: []const u8) bool {
    if (os != .windows) return std.fs.path.isAbsolutePosix(path);
    // `std.fs.path.isAbsoluteWindows` also takes a rooted path (`\x`), a folder of the current
    // drive; the server needs the drive or the share, so a rooted path is relative here.
    return switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute, .local_device, .root_local_device => true,
        .rooted, .drive_relative, .relative => false,
    };
}

/// The components after the root of an absolute path, `.` not counted, stay within
/// COMPONENTS_MAX.
fn check_components(os: Os, path: []const u8) Error!void {
    assert(path.len <= PATH_BYTES_MAX);
    const root = if (os == .windows) std.fs.path.parsePathWindows(u8, path).root.len else 0;
    var parts = std.mem.tokenizeAny(u8, path[root..], if (os == .windows) "/\\" else "/");
    var components: u32 = 0;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        components += 1;
        if (components > COMPONENTS_MAX) return error.TooManyComponents;
    }
}

/// The length of a Windows folder without the separator that std keeps after a UNC share
/// (`\\server\share\`): a folder in normal form has no trailing separator. A bare `\\` keeps
/// both, so the path stays absolute.
fn share_trimmed_len(path: []const u8) usize {
    if (path.len <= 2) return path.len;
    if (std.fs.path.getWin32PathType(u8, path) != .unc_absolute) return path.len;
    if (!is_separator(.windows, path[path.len - 1])) return path.len;
    return path.len - 1;
}

/// The lexical normal form of an absolute path: one separator between components, no `.`
/// component, `..` removes the component before it (never the root), no trailing separator
/// except in the root. Windows: separators become `\` and the drive letter upper case. The
/// file system is not read: `real_path` resolves links.
pub fn normalize(gpa: std.mem.Allocator, os: Os, path: []const u8) Error![]u8 {
    if (path.len > PATH_BYTES_MAX) return error.PathTooLong;
    if (!is_absolute(os, path)) return error.NotAbsolute;
    try check_components(os, path);
    if (os != .windows) return std.fs.path.resolveAllocPosix(gpa, &.{path});
    const resolved = try std.fs.path.resolveAllocWindows(gpa, &.{path});
    errdefer gpa.free(resolved);
    const trimmed = share_trimmed_len(resolved);
    if (trimmed == resolved.len) return resolved;
    return gpa.realloc(resolved, trimmed);
}

/// `path` made absolute against `base` (an absolute folder, the working folder), in normal form.
pub fn absolute(gpa: std.mem.Allocator, os: Os, base: []const u8, path: []const u8) Error![]u8 {
    if (is_absolute(os, path)) return normalize(gpa, os, path);
    if (!is_absolute(os, base)) return error.NotAbsolute;
    const joined = try join(gpa, os, &.{ base, path });
    defer gpa.free(joined);
    return normalize(gpa, os, joined);
}

/// The parts joined with one separator each; empty parts are skipped.
pub fn join(gpa: std.mem.Allocator, os: Os, parts: []const []const u8) Error![]u8 {
    var total: usize = 0;
    for (parts) |part| total += part.len + 1;
    if (total > PATH_BYTES_MAX) return error.PathTooLong;
    var out: std.ArrayList(u8) = try .initCapacity(gpa, total);
    errdefer out.deinit(gpa);
    for (parts) |part| {
        if (part.len == 0) continue;
        const ends_with_separator = out.items.len > 0 and is_separator(os, out.items[out.items.len - 1]);
        if (out.items.len > 0 and !ends_with_separator) out.appendAssumeCapacity(os.separator());
        out.appendSliceAssumeCapacity(part);
    }
    return out.toOwnedSlice(gpa);
}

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

/// The user's folders. `home` holds `.ymir/settings.json` on every system; `local_app_data`
/// is the Windows state parent (`%LOCALAPPDATA%`), empty elsewhere.
pub const Folders = struct {
    home: []const u8,
    local_app_data: []const u8 = "",
};

/// The user's folders from the environment: HOME on macOS and Linux; USERPROFILE and
/// LOCALAPPDATA on Windows. The values are views into `env`.
pub fn folders_from_env(os: Os, env: *const std.process.Environ.Map) Error!Folders {
    if (os != .windows) {
        const home = env.get("HOME") orelse return error.NoHome;
        if (!is_absolute(os, home)) return error.NoHome;
        return .{ .home = home };
    }
    const home = env.get("USERPROFILE") orelse return error.NoHome;
    if (!is_absolute(os, home)) return error.NoHome;
    const local = env.get("LOCALAPPDATA") orelse return error.NoLocalAppData;
    if (!is_absolute(os, local)) return error.NoLocalAppData;
    return .{ .home = home, .local_app_data = local };
}

/// The account root for hard locks. A private session HOME must not move this root.
pub fn account_home(gpa: std.mem.Allocator) Error![]u8 {
    if (Os.native == .windows) return windows_folders.profile(gpa);
    const uid = std.c.getuid();
    const record_bytes_max = 1024 * 1024;
    var size: usize = 4096;
    while (size <= record_bytes_max) : (size *= 2) {
        const buffer = try gpa.alloc(u8, size);
        defer gpa.free(buffer);
        var record: std.c.passwd = undefined;
        var result: ?*std.c.passwd = null;
        const status = std.c.getpwuid_r(uid, &record, buffer.ptr, buffer.len, &result);
        if (status == @backingInt(std.c.E.RANGE)) continue;
        if (status != 0 or result == null) return error.NoHome;
        const dir = std.mem.span(record.dir orelse return error.NoHome);
        return normalize(gpa, Os.native, dir);
    }
    return error.NoHome;
}

/// The user's folders of this process: the environment first (tests set it), then on Windows
/// the known folders of the shell (FOLDERID_Profile, FOLDERID_LocalAppData). Free with
/// `free_folders`.
pub fn native_folders(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) Error!Folders {
    const from_env = folders_from_env(Os.native, env);
    if (from_env) |folders| {
        return .{
            .home = try gpa.dupe(u8, folders.home),
            .local_app_data = try gpa.dupe(u8, folders.local_app_data),
        };
    } else |err| {
        if (Os.native != .windows) return err;
    }
    const home = try windows_folders.profile(gpa);
    errdefer gpa.free(home);
    const local = try windows_folders.local_app_data(gpa);
    return .{ .home = home, .local_app_data = local };
}

pub fn free_folders(gpa: std.mem.Allocator, folders: Folders) void {
    gpa.free(folders.home);
    gpa.free(folders.local_app_data);
}

/// The state root override: the `--state` value, else YMIR_STATE_DIR; empty values count as
/// absent.
pub fn state_override(flag: ?[]const u8, env: *const std.process.Environ.Map) ?[]const u8 {
    if (flag) |value| {
        if (value.len > 0) return value;
    }
    const value = env.get(STATE_ENV) orelse return null;
    return if (value.len > 0) value else null;
}

/// Where the global state lives. Every global file (databases, sockets or pipes, plugins,
/// keys, crash records) derives from `root`; the global settings layer is `settings_file`.
pub const StateLayout = struct {
    root: []u8,
    settings_file: []u8,

    pub fn deinit(layout: *StateLayout, gpa: std.mem.Allocator) void {
        gpa.free(layout.root);
        gpa.free(layout.settings_file);
        layout.* = undefined;
    }

    /// A file or folder of the global root, by its name in the state layout.
    pub fn file(layout: *const StateLayout, gpa: std.mem.Allocator, os: Os, name: []const u8) Error![]u8 {
        return join(gpa, os, &.{ layout.root, name });
    }
};

/// The global state layout. An override (`--state DIR` or YMIR_STATE_DIR, made absolute
/// against `working_folder`) replaces the root for every global file, the settings file too.
/// Without one: `~/.ymir` on macOS and Linux; on Windows the state is in
/// `%LOCALAPPDATA%\ymir` and the settings file in `%USERPROFILE%\.ymir\settings.json`.
pub fn state_layout(
    gpa: std.mem.Allocator,
    os: Os,
    folders: Folders,
    override: ?[]const u8,
    working_folder: []const u8,
) Error!StateLayout {
    if (override) |dir| {
        const root = try absolute(gpa, os, working_folder, dir);
        errdefer gpa.free(root);
        return .{ .root = root, .settings_file = try join(gpa, os, &.{ root, SETTINGS_FILE }) };
    }
    const home = try normalize(gpa, os, folders.home);
    defer gpa.free(home);
    const settings_file = try join(gpa, os, &.{ home, STATE_FOLDER, SETTINGS_FILE });
    errdefer gpa.free(settings_file);
    if (os == .windows) {
        if (folders.local_app_data.len == 0) return error.NoLocalAppData;
        const local = try normalize(gpa, os, folders.local_app_data);
        defer gpa.free(local);
        return .{ .root = try join(gpa, os, &.{ local, "ymir" }), .settings_file = settings_file };
    }
    return .{ .root = try join(gpa, os, &.{ home, STATE_FOLDER }), .settings_file = settings_file };
}

/// The folder for temporary files: TMPDIR (else `/tmp`) on macOS and Linux; TEMP, then TMP,
/// else `%LOCALAPPDATA%\Temp` on Windows.
pub fn temp_folder(
    gpa: std.mem.Allocator,
    os: Os,
    env: *const std.process.Environ.Map,
    folders: Folders,
) Error![]u8 {
    const names: []const []const u8 = if (os == .windows) &.{ "TEMP", "TMP" } else &.{"TMPDIR"};
    for (names) |name| {
        if (env.get(name)) |value| {
            if (is_absolute(os, value)) return normalize(gpa, os, value);
        }
    }
    if (os != .windows) return gpa.dupe(u8, "/tmp");
    if (folders.local_app_data.len == 0) return error.NoLocalAppData;
    return join(gpa, os, &.{ folders.local_app_data, "Temp" });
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

pub fn project_file(gpa: std.mem.Allocator, os: Os, root: []const u8, which: ProjectFile) Error![]u8 {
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
    /// `.ymir/local/runs/<id>`: a worker run's durable results.
    run,
    /// `.ymir/local/tmp/<id>`: a run's scratch, removed at cleanup.
    scratch,
    /// `.ymir/local/worktrees/<id>`: a run's git worktree.
    worktree,
};

pub fn run_file(gpa: std.mem.Allocator, os: Os, root: []const u8, which: RunFile, id: []const u8) Error![]u8 {
    if (id.len == 0 or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.BadName;
    for (id) |c| {
        if (is_separator(os, c) or c == '\\' or c == 0) return error.BadName;
    }
    const local = &[_][]const u8{ root, STATE_FOLDER, "local" };
    return switch (which) {
        .session => join(gpa, os, local ++ &[_][]const u8{ "sessions", id }),
        .session_settings => join(gpa, os, local ++ &[_][]const u8{ "sessions", id, SETTINGS_FILE }),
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
pub fn project_root(gpa: std.mem.Allocator, os: Os, working_folder: []const u8, probe: Probe) Error![]u8 {
    assert(is_absolute(os, working_folder));
    const candidate_buffer = try gpa.alloc(u8, working_folder.len + 5);
    defer gpa.free(candidate_buffer);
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
        if (probe.exists(candidate_buffer[0..count])) return gpa.dupe(u8, folder);
        folder = parent(os, folder) orelse return gpa.dupe(u8, working_folder);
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
    const win_temp = try temp_folder(gpa, .windows, &none, .{ .home = "C:\\u", .local_app_data = "C:\\l" });
    defer gpa.free(win_temp);
    try testing.expectEqualStrings("C:\\l\\Temp", win_temp);

    const shared = try project_file(gpa, .linux, "/r", .shared_settings);
    defer gpa.free(shared);
    try testing.expectEqualStrings("/r/.ymir/settings.json", shared);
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

fn expect_root(os: Os, entries: []const []const u8, working: []const u8, expected: []const u8) !void {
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
    try expect_root(.linux, &.{ "/w/repo/.git", "/w/repo/.ymir/local/worktrees/r1/.git" }, "/w/repo/.ymir/local/worktrees/r1/x", "/w/repo/.ymir/local/worktrees/r1");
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
    if (Os.native == .windows) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoHome, native_folders(testing.allocator, &env));
    const account = try account_home(testing.allocator);
    defer testing.allocator.free(account);
    try testing.expect(is_absolute(.native, account));
}

test "paths: folders and state layout" {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try testing.expectError(error.NoHome, folders_from_env(.linux, &env));
    try env.put("HOME", "/home/u");
    try env.put("USERPROFILE", "C:\\Users\\u");
    try env.put("LOCALAPPDATA", "C:\\Users\\u\\AppData\\Local");
    const native = try native_folders(gpa, &env);
    defer free_folders(gpa, native);
    try testing.expect(native.home.len > 0);

    var unix = try state_layout(gpa, .linux, try folders_from_env(.linux, &env), null, "/w");
    defer unix.deinit(gpa);
    try testing.expectEqualStrings("/home/u/.ymir", unix.root);
    try testing.expectEqualStrings("/home/u/.ymir/settings.json", unix.settings_file);
    const windows_folders_found = try folders_from_env(.windows, &env);
    var windows = try state_layout(gpa, .windows, windows_folders_found, null, "C:\\w");
    defer windows.deinit(gpa);
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Local\\ymir", windows.root);
    try testing.expectEqualStrings("C:\\Users\\u\\.ymir\\settings.json", windows.settings_file);

    try testing.expect(state_override(null, &env) == null);
    try env.put(STATE_ENV, "dev-state");
    try testing.expectEqualStrings("dev-state", state_override(null, &env).?);
    try testing.expectEqualStrings("/s", state_override("/s", &env).?);
    var moved = try state_layout(gpa, .linux, .{ .home = "/home/u" }, state_override(null, &env), "/w");
    defer moved.deinit(gpa);
    try testing.expectEqualStrings("/w/dev-state", moved.root);
    try testing.expectEqualStrings("/w/dev-state/settings.json", moved.settings_file);
}
