//! The state layout and temporary folder rules shared by the server and GUI.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
pub const windows_folders = @import("windows_folders.zig");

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
pub const HARNESS_ENV = "YMIR_PROC_HARNESS";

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
    /// A test build asked for the real account's state folder or live project folder without an
    /// injected fake or override.
    RealUserStateInTest,
} || std.mem.Allocator.Error;

pub fn is_separator(os: Os, c: u8) bool {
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
pub fn share_trimmed_len(path: []const u8) usize {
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
        const ends_with_separator = out.items.len > 0 and
            is_separator(os, out.items[out.items.len - 1]);
        if (out.items.len > 0 and !ends_with_separator) out.appendAssumeCapacity(os.separator());
        out.appendSliceAssumeCapacity(part);
    }
    return out.toOwnedSlice(gpa);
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
        const home = try gpa.dupe(u8, folders.home);
        errdefer gpa.free(home);
        return .{
            .home = home,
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
    pub fn file(
        layout: *const StateLayout,
        gpa: std.mem.Allocator,
        os: Os,
        name: []const u8,
    ) Error![]u8 {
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
    var layout: StateLayout = blk: {
        if (override) |dir| {
            const root = try absolute(gpa, os, working_folder, dir);
            errdefer gpa.free(root);
            break :blk .{
                .root = root,
                .settings_file = try join(gpa, os, &.{ root, SETTINGS_FILE }),
            };
        }
        const home = try normalize(gpa, os, folders.home);
        defer gpa.free(home);
        const settings_file = try join(gpa, os, &.{ home, STATE_FOLDER, SETTINGS_FILE });
        errdefer gpa.free(settings_file);
        if (os == .windows) {
            if (folders.local_app_data.len == 0) return error.NoLocalAppData;
            const local = try normalize(gpa, os, folders.local_app_data);
            defer gpa.free(local);
            break :blk .{
                .root = try join(gpa, os, &.{ local, "ymir" }),
                .settings_file = settings_file,
            };
        }
        break :blk .{
            .root = try join(gpa, os, &.{ home, STATE_FOLDER }),
            .settings_file = settings_file,
        };
    };
    errdefer layout.deinit(gpa);
    if (should_refuse_real_user_state(builtin.is_test, has_harness_env()) and os == Os.native) {
        try refuse_real_user_state_in_test(gpa, layout.root, layout.settings_file);
    }
    return layout;
}

const win_env = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetEnvironmentVariableW(
        lpName: [*:0]const u16,
        lpBuffer: ?[*]u16,
        nSize: u32,
    ) callconv(.winapi) u32;
} else struct {};

/// True when `YMIR_PROC_HARNESS` is present in this process's environment (even if empty or
/// malformed), so spawned binaries fail closed on real account state.
pub fn has_harness_env() bool {
    if (comptime builtin.os.tag == .windows) {
        var buf: [1]u16 = undefined;
        const name = std.unicode.utf8ToUtf16LeStringLiteral(HARNESS_ENV);
        const len = win_env.GetEnvironmentVariableW(name, &buf, buf.len);
        if (len > 0) return true;
        return std.os.windows.kernel32.GetLastError() != .ENVVAR_NOT_FOUND;
    }
    return std.c.getenv(HARNESS_ENV) != null;
}

pub fn should_refuse_real_user_state(is_test: bool, harness_set: bool) bool {
    return is_test or harness_set;
}

/// Normalize `candidate` (when absolute) and refuse it if it enters the real account's state
/// folder (`~/.ymir` on POSIX, `%LOCALAPPDATA%\ymir` on Windows).
pub fn refuse_real_user_state_for_path(
    gpa: std.mem.Allocator,
    os: Os,
    candidate: []const u8,
) Error!void {
    if (os != Os.native) return;
    if (is_absolute(os, candidate)) {
        const normal = try normalize(gpa, os, candidate);
        defer gpa.free(normal);
        try refuse_real_user_state_in_test(gpa, normal, normal);
        return;
    }
    try refuse_real_user_state_in_test(gpa, candidate, candidate);
}

const MAC_DATA_VOLUME = "/System/Volumes/Data";

fn without_data_volume(os: Os, path: []const u8) []const u8 {
    if (os != .macos) return path;
    const len = MAC_DATA_VOLUME.len;
    if (path.len <= len or path[len] != '/') return path;
    if (!std.ascii.eqlIgnoreCase(path[0..len], MAC_DATA_VOLUME)) return path;
    return path[len..];
}

fn fold_byte(os: Os, byte: u8) u8 {
    if (os == .windows and byte == '/') return '\\';
    return if (os.case_insensitive()) std.ascii.toLower(byte) else byte;
}

fn path_in_protected(os: Os, candidate: []const u8, protected: []const u8) bool {
    const path = without_data_volume(os, candidate);
    const root = without_data_volume(os, protected);
    if (root.len == 0 or path.len < root.len) return false;
    if (path.len > root.len and !is_separator(os, path[root.len])) return false;
    for (path[0..root.len], root) |a, b| {
        if (fold_byte(os, a) != fold_byte(os, b)) return false;
    }
    return true;
}

pub fn refuse_real_user_state_in_test(
    gpa: std.mem.Allocator,
    root: []const u8,
    settings_file: []const u8,
) Error!void {
    const real_home: ?[]u8 = account_home(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (real_home) |home| {
        defer gpa.free(home);
        const real_state = try join(gpa, Os.native, &.{ home, STATE_FOLDER });
        defer gpa.free(real_state);
        if (path_in_protected(Os.native, root, real_state) or
            path_in_protected(Os.native, settings_file, real_state))
        {
            return error.RealUserStateInTest;
        }
    }
    if (Os.native == .windows) {
        const real_local: ?[]u8 = windows_folders.local_app_data(gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (real_local) |local| {
            defer gpa.free(local);
            const normal = try normalize(gpa, .windows, local);
            defer gpa.free(normal);
            const real_state = try join(gpa, .windows, &.{ normal, "ymir" });
            defer gpa.free(real_state);
            if (path_in_protected(.windows, root, real_state)) return error.RealUserStateInTest;
        }
    }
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
