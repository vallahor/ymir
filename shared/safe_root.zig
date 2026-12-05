//! Check private roots before a test starts a host or runner. Callers own the private tree
//! and must not change its path layout between the check and the launch.

const std = @import("std");
const state_paths = @import("state_paths");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const PATH_BYTES_MAX = std.fs.max_path_bytes;
const STEPS_MAX = PATH_BYTES_MAX;
const LINKS_MAX = 40;
pub const PATHS_MAX = 32;
pub const HARNESS_ENV = "YMIR_PROC_HARNESS";
const LIVE_PROJECT = "/Users/vallahor/projects/ymir";
const PROJECT_STATE = "/" ++ state_paths.STATE_FOLDER ++ "/local";
const LIVE_STATE = LIVE_PROJECT ++ PROJECT_STATE;
const MAC_DATA_VOLUME = "/System/Volumes/Data";
const TEMP_BASE = if (state_paths.Os.native == .macos) "/private/tmp" else "/tmp";

pub const Options = struct {
    root: []const u8,
    /// Null checks paths before setup. A launch must name its initialized project.
    project: ?[]const u8 = null,
    /// All other directories and socket paths that the child may use.
    paths: []const []const u8 = &.{},
};

pub const Failure = struct {
    path: []const u8 = "",
    suffix: []const u8 = "",
};

pub const Error = error{
    UnsupportedPlatform,
    BadPath,
    CannotResolve,
    TooManyPaths,
    NoAccountHome,
    CannotCreateRoot,
    CannotInitGit,
    HarnessAccountEffect,
    LiveProjectState,
    RealHomeState,
    OutsideTestRoot,
    ForeignGit,
    ProjectNotInitialized,
} || Allocator.Error;

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.UnsupportedPlatform => "the guard does not support this platform",
        error.BadPath => "use an absolute path within the path length limit",
        error.CannotResolve => "cannot inspect the path or its Git boundary",
        error.TooManyPaths => "too many paths to check",
        error.NoAccountHome => "cannot find the real account home",
        error.CannotCreateRoot => "cannot create a private root",
        error.CannotInitGit => "git init failed in the fixture project",
        error.HarnessAccountEffect => "a test harness may not use or renew the account login",
        error.LiveProjectState => "path enters the live project state",
        error.RealHomeState => "path enters the real account's .ymir",
        error.OutsideTestRoot => "path is outside the per-test root",
        error.ForeignGit => "the nearest .git is not the fixture's own .git",
        error.ProjectNotInitialized => "the fixture project needs its own git init",
        error.OutOfMemory => "cannot allocate path storage",
    };
}

/// Refuse account-wide effects if a harness owns the process. A malformed marker is
/// still a harness marker even if the lifeline cannot use it as a process ID.
pub fn check_account_effect(env: *const std.process.Environ.Map) Error!void {
    if (env.get(HARNESS_ENV) != null) return error.HarnessAccountEffect;
}

pub fn require(gpa: Allocator, io: Io, options: Options) Error!void {
    var failure: Failure = .{};
    check(gpa, io, options, &failure) catch |err| {
        std.debug.print("safe-root: {s}{s}: {s}\n", .{
            failure.path, failure.suffix, describe(err),
        });
        return err;
    };
}

/// Create a short, private root for a host fixture. The caller owns the tree and the path.
pub fn create_host_root(gpa: Allocator, io: Io) Error![]u8 {
    if (comptime state_paths.Os.native == .windows) return error.UnsupportedPlatform;
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/env", "-i", "/usr/bin/mktemp", "-d", "/tmp/yh.XXXXXXXX" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CannotCreateRoot,
    };
    defer gpa.free(result.stderr);
    errdefer gpa.free(result.stdout);
    if (!result.term.success()) return error.CannotCreateRoot;
    const path = std.mem.trimEnd(u8, result.stdout, "\n");
    errdefer Io.Dir.cwd().deleteTree(io, path) catch |err|
        std.log.warn("host test root {s} stays: {t}", .{ path, err });
    try check(gpa, io, .{ .root = path }, null);
    const owned = try gpa.dupe(u8, path);
    gpa.free(result.stdout);
    return owned;
}

/// Create a short private root for test sockets. The caller owns the tree and the path.
pub fn create(gpa: Allocator, io: Io, failure: ?*Failure) Error![]u8 {
    if (failure) |out| out.path = TEMP_BASE;
    if (comptime state_paths.Os.native == .windows) return error.UnsupportedPlatform;
    for (0..8) |_| {
        var random: [8]u8 = undefined;
        io.randomSecure(&random) catch return error.CannotCreateRoot;
        const name = std.fmt.bytesToHex(random, .lower);
        const path = try gpa.print("{s}/yr_{s}", .{ TEMP_BASE, &name });
        errdefer gpa.free(path);
        try check(gpa, io, .{ .root = path }, null);
        Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                gpa.free(path);
                continue;
            },
            else => return error.CannotCreateRoot,
        };
        return path;
    }
    return error.CannotCreateRoot;
}

/// Initialize only a path that has passed preflight. The directory must exist.
pub fn init_git(gpa: Allocator, io: Io, root: []const u8, project: []const u8) Error!void {
    try require(gpa, io, .{ .root = root, .paths = &.{project} });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", root);
    try env.put("TMPDIR", root);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/git", "init", "--quiet", "--template=" },
        .cwd = .{ .path = project },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
    }) catch return error.CannotInitGit;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("safe-root: {s}: git init: {s}\n", .{ project, result.stderr });
        return error.CannotInitGit;
    }
}

pub fn check(gpa: Allocator, io: Io, options: Options, failure: ?*Failure) Error!void {
    if (failure) |out| out.* = .{ .path = options.root };
    switch (state_paths.Os.native) {
        .linux, .macos => {},
        .windows => return error.UnsupportedPlatform,
    }
    if (options.paths.len > PATHS_MAX) return error.TooManyPaths;
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const policy = try Policy.init(arena, io);
    const root = try policy.resolve(arena, io, options.root);
    if (std.mem.eql(u8, root, "/")) return error.BadPath;
    if (parent(root)) |outer| try no_git_until(io, outer, null);

    var project: ?[]const u8 = null;
    if (options.project) |path| {
        if (failure) |out| out.path = path;
        const resolved = try policy.resolve(arena, io, path);
        if (!inside(resolved, root)) return error.OutsideTestRoot;
        if (!same(resolved, root)) {
            try no_git_until(io, parent(resolved).?, root);
            if (try git_kind(io, root) != null) return error.ForeignGit;
        }
        try initialized(io, resolved);
        if (failure) |out| out.suffix = PROJECT_STATE;
        const state_path = try arena.print("{s}{s}", .{ resolved, PROJECT_STATE });
        const state = try policy.resolve(arena, io, state_path);
        if (!inside(state, resolved)) return error.OutsideTestRoot;
        try no_git_until(io, state, resolved);
        project = resolved;
    }
    if (failure) |out| out.* = .{ .path = options.root };
    if (try git_kind(io, root) != null) try initialized(io, root);

    for (options.paths) |path| {
        if (failure) |out| out.path = path;
        const resolved = try policy.resolve(arena, io, path);
        if (!inside(resolved, root)) return error.OutsideTestRoot;
        const boundary = if (project) |repo| (if (inside(resolved, repo)) repo else root) else root;
        try no_git_until(io, resolved, boundary);
    }
}

const Policy = struct {
    live_state: []const u8 = LIVE_STATE,
    home_state: []const u8 = "",
    real_home_state: []const u8 = "",

    fn init(arena: Allocator, io: Io) Error!Policy {
        var policy: Policy = .{};
        const account = state_paths.account_home(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NoAccountHome,
        };
        policy.home_state = try arena.print("{s}/.ymir", .{account});
        const home = try policy.resolve(arena, io, account);
        policy.real_home_state = try arena.print("{s}/.ymir", .{home});
        const config = try policy.resolve(arena, io, LIVE_PROJECT ++ "/.ymir");
        policy.live_state = try arena.print("{s}/local", .{config});
        return policy;
    }

    fn deny(policy: Policy, path: []const u8) Error!void {
        if (protected_prefix(path, LIVE_STATE)) return error.LiveProjectState;
        if (protected_prefix(path, policy.live_state)) return error.LiveProjectState;
        if (protected_prefix(path, policy.home_state)) return error.RealHomeState;
        if (protected_prefix(path, policy.real_home_state)) return error.RealHomeState;
    }

    /// Follow links one component at a time. `realPathFile` on the full input could first
    /// open a protected path. Check each prefix before asking the file system about it, and
    /// never ask it about the protected directories themselves. Missing suffixes are valid
    /// for paths that setup or the host will create.
    fn resolve(policy: Policy, arena: Allocator, io: Io, input: []const u8) Error![]const u8 {
        if (!valid(input) or input[0] != '/') return error.BadPath;
        try policy.deny(input);
        var pending = input;
        var resolved: [PATH_BYTES_MAX]u8 = undefined;
        resolved[0] = '/';
        var len: usize = 1;
        var links: u32 = 0;
        for (0..STEPS_MAX) |_| {
            pending = std.mem.trimStart(u8, pending, "/");
            if (pending.len == 0) return arena.dupe(u8, resolved[0..len]);
            const component, const rest = std.mem.cutScalar(u8, pending, '/') orelse
                .{ pending, "" };
            pending = rest;
            if (std.mem.eql(u8, component, ".")) continue;
            if (std.mem.eql(u8, component, "..")) {
                if (parent(resolved[0..len])) |up| len = up.len;
                continue;
            }
            const before = len;
            if (len > 1) {
                if (len == resolved.len) return error.BadPath;
                resolved[len] = '/';
                len += 1;
            }
            if (component.len >= resolved.len - len) return error.BadPath;
            @memcpy(resolved[len..][0..component.len], component);
            len += component.len;
            const candidate = resolved[0..len];
            try policy.deny(candidate);
            var target: [PATH_BYTES_MAX]u8 = undefined;
            const count = Io.Dir.readLinkAbsolute(io, candidate, &target) catch |err| switch (err) {
                error.NotLink, error.FileNotFound => continue,
                else => return error.CannotResolve,
            };
            if (links == LINKS_MAX or !valid(target[0..count])) return error.CannotResolve;
            links += 1;
            len = if (target[0] == '/') 1 else before;
            if (count + 1 + pending.len >= PATH_BYTES_MAX) return error.BadPath;
            pending = try arena.print("{s}/{s}", .{ target[0..count], pending });
            if (target[0] == '/') try policy.deny(pending);
        }
        return error.CannotResolve;
    }
};

fn same(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn inside(path: []const u8, root: []const u8) bool {
    if (!prefix_boundary(path, root)) return false;
    return same(path[0..root.len], root);
}

fn prefix_boundary(path: []const u8, root: []const u8) bool {
    if (root.len == 0 or path.len < root.len) return false;
    return path.len == root.len or root.len == 1 or path[root.len] == '/';
}

fn protected_prefix(path: []const u8, root: []const u8) bool {
    if (comptime state_paths.Os.native != .macos) return inside(path, root);
    const spelling = without_data_volume(path);
    const protected = without_data_volume(root);
    if (!prefix_boundary(spelling, protected)) return false;
    return std.ascii.eqlIgnoreCase(spelling[0..protected.len], protected);
}

// On macOS a firmlink can reach the Data volume without a readlink target. Use both
// spellings for refusals, but require exact containment on case-sensitive volumes too.
fn without_data_volume(path: []const u8) []const u8 {
    const len = MAC_DATA_VOLUME.len;
    if (path.len <= len or path[len] != '/') return path;
    if (!std.ascii.eqlIgnoreCase(path[0..len], MAC_DATA_VOLUME)) return path;
    return path[len..];
}

fn valid(path: []const u8) bool {
    return path.len != 0 and path.len < PATH_BYTES_MAX and std.mem.findScalar(u8, path, 0) == null;
}

fn parent(path: []const u8) ?[]const u8 {
    return std.fs.path.dirnamePosix(path);
}

fn entry_kind(io: Io, root: []const u8, name: []const u8) Error!?Io.File.Kind {
    var buffer: [PATH_BYTES_MAX]u8 = undefined;
    const sep = if (std.mem.eql(u8, root, "/")) "" else "/";
    const path = std.mem.print(&buffer, "{s}{s}{s}", .{ root, sep, name }) catch
        return error.BadPath;
    if (path.len >= PATH_BYTES_MAX) return error.BadPath;
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return error.CannotResolve,
        };
    return stat.kind;
}

fn git_kind(io: Io, path: []const u8) Error!?Io.File.Kind {
    return entry_kind(io, path, ".git");
}

fn initialized(io: Io, path: []const u8) Error!void {
    // A worktree pointer, a link, and an empty .git directory are not a private repository.
    if (try git_kind(io, path) != .directory) return error.ProjectNotInitialized;
    if (try entry_kind(io, path, ".git/commondir") != null) return error.ForeignGit;
    for ([_][]const u8{ ".git/HEAD", ".git/config" }) |name| {
        if (try entry_kind(io, path, name) != .file) return error.ProjectNotInitialized;
    }
    for ([_][]const u8{ ".git/objects", ".git/refs" }) |name| {
        if (try entry_kind(io, path, name) != .directory) return error.ProjectNotInitialized;
    }
}

fn no_git_until(io: Io, start: []const u8, boundary: ?[]const u8) Error!void {
    var path = start;
    for (0..STEPS_MAX) |_| {
        if (boundary) |stop| if (same(path, stop)) return;
        if (try git_kind(io, path) != null) return error.ForeignGit;
        path = parent(path) orelse return;
    }
    return error.CannotResolve;
}

const testing = std.testing;
const test_gpa = testing.allocator;
const test_io = testing.io;

fn test_root() ![]u8 {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    return create(test_gpa, test_io, null);
}

fn remove_test_root(root: []u8) void {
    defer test_gpa.free(root);
    Io.Dir.cwd().deleteTree(test_io, root) catch |err|
        std.log.warn("safe-root test: {s}: {t}", .{ root, err });
}

test "safe-root: refuse the live project state without opening it" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = LIVE_STATE,
    }, null));
}

test "safe-root: refuse the live project temporary folder" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = LIVE_STATE ++ "/tmp",
    }, null));
}

test "safe-root: refuse the real home state without opening it" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    const home = try state_paths.account_home(test_gpa);
    defer test_gpa.free(home);
    const state = try test_gpa.print("{s}/.ymir", .{home});
    defer test_gpa.free(state);
    try testing.expectError(error.RealHomeState, check(test_gpa, test_io, .{
        .root = state,
    }, null));
}

test "safe-root: refuse the macOS Data-volume spellings of protected paths" {
    // skip: macOS-only test.
    if (state_paths.Os.native != .macos) return error.SkipZigTest;
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = MAC_DATA_VOLUME ++ LIVE_STATE ++ "/tmp",
    }, null));
    const home = try state_paths.account_home(test_gpa);
    defer test_gpa.free(home);
    const state = try test_gpa.print("{s}{s}/.ymir", .{ MAC_DATA_VOLUME, home });
    defer test_gpa.free(state);
    try expect_link_refused(state, error.RealHomeState);
}

fn expect_link_refused(target: []const u8, expected: Error) !void {
    const root = try test_root();
    defer remove_test_root(root);
    const link = try test_gpa.print("{s}/alias", .{root});
    defer test_gpa.free(link);
    // A dangling link suffices: the guard need not stat or open the target.
    try Io.Dir.symLinkAbsolute(test_io, target, link, .{ .is_directory = true });
    var failure: Failure = .{};
    try testing.expectError(expected, check(test_gpa, test_io, .{
        .root = root,
        .paths = &.{link},
    }, &failure));
    try testing.expectEqualStrings(link, failure.path);
}

test "safe-root: refuse a symlink into the live project state" {
    try expect_link_refused(LIVE_STATE ++ "/tmp", error.LiveProjectState);
}

test "safe-root: refuse a symlink into the real home state" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    const home = try state_paths.account_home(test_gpa);
    defer test_gpa.free(home);
    const state = try test_gpa.print("{s}/.ymir", .{home});
    defer test_gpa.free(state);
    try expect_link_refused(state, error.RealHomeState);
}

test "safe-root: refuse a fixture without its own .git" {
    const root = try test_root();
    defer remove_test_root(root);
    try testing.expectError(error.ProjectNotInitialized, check(test_gpa, test_io, .{
        .root = root,
        .project = root,
    }, null));
}

test "safe-root: refuse the implicit project state when it reaches protected state" {
    const root = try test_root();
    defer remove_test_root(root);
    try init_git(test_gpa, test_io, root, root);
    const link = try test_gpa.print("{s}/.ymir", .{root});
    defer test_gpa.free(link);
    try Io.Dir.symLinkAbsolute(test_io, LIVE_PROJECT ++ "/.ymir", link, .{ .is_directory = true });
    var failure: Failure = .{};
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = root,
        .project = root,
    }, &failure));
    try testing.expectEqualStrings(root, failure.path);
    try testing.expectEqualStrings(PROJECT_STATE, failure.suffix);
}

test "safe-root: refuse an empty .git instead of git init" {
    const root = try test_root();
    defer remove_test_root(root);
    const git = try test_gpa.print("{s}/.git", .{root});
    defer test_gpa.free(git);
    try Io.Dir.createDirAbsolute(test_io, git, .default_dir);
    try testing.expectError(error.ProjectNotInitialized, check(test_gpa, test_io, .{
        .root = root,
        .project = root,
    }, null));
}

test "safe-root: refuse a Git link instead of git init" {
    const root = try test_root();
    defer remove_test_root(root);
    const git = try test_gpa.print("{s}/.git", .{root});
    defer test_gpa.free(git);
    try Io.Dir.symLinkAbsolute(test_io, root, git, .{ .is_directory = true });
    try testing.expectError(error.ProjectNotInitialized, check(test_gpa, test_io, .{
        .root = root,
        .project = root,
    }, null));
}

test "safe-root: refuse a Git worktree pointer instead of git init" {
    const root = try test_root();
    defer remove_test_root(root);
    const dir = try Io.Dir.openDirAbsolute(test_io, root, .{});
    defer dir.close(test_io);
    try dir.writeFile(test_io, .{ .sub_path = ".git", .data = "gitdir: unavailable\n" });
    try testing.expectError(error.ProjectNotInitialized, check(test_gpa, test_io, .{
        .root = root,
        .project = root,
    }, null));
}

test "safe-root: refuse a Git directory that uses a separate common directory" {
    const root = try test_root();
    defer remove_test_root(root);
    try init_git(test_gpa, test_io, root, root);
    const dir = try Io.Dir.openDirAbsolute(test_io, root, .{});
    defer dir.close(test_io);
    try dir.writeFile(test_io, .{ .sub_path = ".git/commondir", .data = "unavailable\n" });
    try testing.expectError(error.ForeignGit, check(test_gpa, test_io, .{
        .root = root,
        .project = root,
    }, null));
}

test "safe-root: refuse a nested fixture in another repository" {
    const outer = try test_root();
    defer remove_test_root(outer);
    try init_git(test_gpa, test_io, outer, outer);
    const nested = try test_gpa.print("{s}/nested", .{outer});
    defer test_gpa.free(nested);
    try Io.Dir.createDirAbsolute(test_io, nested, .default_dir);
    try testing.expectError(error.ForeignGit, check(test_gpa, test_io, .{
        .root = nested,
        .project = nested,
    }, null));
    try testing.expectError(error.ForeignGit, check(test_gpa, test_io, .{
        .root = outer,
        .project = nested,
    }, null));
}

test "safe-root: refuse a child path outside its per-test root" {
    const root = try test_root();
    defer remove_test_root(root);
    const outside = try test_root();
    defer remove_test_root(outside);
    try testing.expectError(error.OutsideTestRoot, check(test_gpa, test_io, .{
        .root = root,
        .paths = &.{outside},
    }, null));
}

test "safe-root: accept a fresh /tmp fixture with its own git init" {
    const root = try test_root();
    defer remove_test_root(root);
    try init_git(test_gpa, test_io, root, root);
    const socket = try test_gpa.print("{s}/state/run/host", .{root});
    defer test_gpa.free(socket);
    try check(test_gpa, test_io, .{ .root = root, .project = root, .paths = &.{socket} }, null);
}
