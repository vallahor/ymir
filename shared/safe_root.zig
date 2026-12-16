//! Check private roots before a test starts a host or runner. Callers own the private tree
//! and must not change its path layout between the check and the launch.

const std = @import("std");
const builtin = @import("builtin");
const state_paths = @import("state_paths");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const PATH_BYTES_MAX = std.fs.max_path_bytes;
const STEPS_MAX = PATH_BYTES_MAX;
const LINKS_MAX = 40;
pub const PATHS_MAX = 32;
pub const HARNESS_ENV = state_paths.HARNESS_ENV;
pub const STATE_DB_ENV = "YMIR_STATE_DB";
pub const OWNER_ENV = "YMIR_PROC_OWNER";
pub const DEFAULT_PATH = "/usr/bin:/bin";
const PROJECT_STATE = "/" ++ state_paths.STATE_FOLDER ++ "/local";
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
    ForbiddenEnvVar,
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
        error.ForbiddenEnvVar => "extra_env may not set forbidden or isolation variables",
        error.OutOfMemory => "cannot allocate path storage",
    };
}

pub const EnvPair = struct {
    name: []const u8,
    value: []const u8,
};

/// Environment configuration for isolated child spawns. Callers must provide checked private
/// `root`, `home`, `tmp`, and `state_dir`. The builder starts from a fresh `Environ.Map` (never
/// cloned from the parent process) and refuses `YMIR_STATE_DB` and `YMIR_PROC_OWNER`.
pub const IsolatedEnv = struct {
    root: []const u8,
    home: []const u8,
    tmp: []const u8,
    state_dir: []const u8,
    /// Optional initialized fixture project inside `root`.
    project: ?[]const u8 = null,
    /// Additional paths inside `root` to verify before spawning.
    extra_paths: []const []const u8 = &.{},
    /// When true, `state_dir` is checked as its own safe root instead of inside `root`
    /// (for consent stores that cannot live under `/tmp`).
    separate_state_root: bool = false,
    /// PATH for the child process.
    path: []const u8 = DEFAULT_PATH,
    /// Value for `YMIR_PROC_HARNESS`; null or empty defaults to this process's PID (or `"1"`).
    harness: ?[]const u8 = null,
    /// Explicit synthetic `YMIR_PROC_OWNER` for lifeline unit tests (never inherited from parent).
    synthetic_owner: ?[]const u8 = null,
    /// Additional environment entries (forbidden/isolation keys are rejected).
    extra_env: []const EnvPair = &.{},
};

pub const IsolatedSpawnOptions = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    stdin: std.process.SpawnOptions.StdIo = .ignore,
    stdout: std.process.SpawnOptions.StdIo = .inherit,
    stderr: std.process.SpawnOptions.StdIo = .inherit,
    pgid: ?std.posix.pid_t = null,
    create_no_window: bool = false,
};

pub const IsolatedRunOptions = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    stdout_limit: Io.Limit = .limited(64 * 1024),
    stderr_limit: Io.Limit = .limited(64 * 1024),
    timeout: Io.Timeout = .none,
};

pub const GitRunOptions = struct {
    args: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    home: ?[]const u8 = null,
    stdout_limit: Io.Limit = .limited(256 * 1024),
    stderr_limit: Io.Limit = .limited(256 * 1024),
    timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
};

const ForbiddenExtraKey = enum {
    ymir_state_db,
    ymir_proc_owner,
    ymir_state_dir,
    ymir_proc_harness,
    home,
    tmpdir,
    path,
    userprofile,
    localappdata,
    appdata,
    temp,
    tmp,

    const MAP = std.StaticStringMap(ForbiddenExtraKey).initComptime(.{
        .{ "ymir_state_db", .ymir_state_db },
        .{ "ymir_proc_owner", .ymir_proc_owner },
        .{ "ymir_state_dir", .ymir_state_dir },
        .{ "ymir_proc_harness", .ymir_proc_harness },
        .{ "home", .home },
        .{ "tmpdir", .tmpdir },
        .{ "path", .path },
        .{ "userprofile", .userprofile },
        .{ "localappdata", .localappdata },
        .{ "appdata", .appdata },
        .{ "temp", .temp },
        .{ "tmp", .tmp },
    });
};

fn is_forbidden_extra_key(name: []const u8) bool {
    var lower: [32]u8 = undefined;
    if (name.len == 0 or name.len > lower.len) return false;
    for (name, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return ForbiddenExtraKey.MAP.get(lower[0..name.len]) != null;
}

fn default_harness_value(buffer: *[24]u8) []const u8 {
    const pid: i64 = switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => 1,
        else => std.c.getpid(),
    };
    return std.mem.print(buffer, "{d}", .{pid}) catch "1";
}

fn windows_inside(candidate: []const u8, root: []const u8) bool {
    if (root.len == 0 or candidate.len < root.len) return false;
    if (candidate.len > root.len and candidate[root.len] != '\\' and root[root.len - 1] != '\\') {
        return false;
    }
    return std.ascii.eqlIgnoreCase(candidate[0..root.len], root);
}

fn check_windows_path(arena: Allocator, path: []const u8, root_norm: ?[]const u8) Error![]u8 {
    if (!valid(path) or !state_paths.is_absolute(.windows, path)) return error.BadPath;
    const norm = state_paths.normalize(arena, .windows, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadPath,
    };
    state_paths.refuse_real_user_state_in_test(arena, norm, norm) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RealUserStateInTest => return error.RealHomeState,
        else => return error.BadPath,
    };
    if (root_norm) |r| {
        if (!windows_inside(norm, r)) return error.OutsideTestRoot;
    }
    return norm;
}

fn check_windows_isolated(gpa: Allocator, config: IsolatedEnv) Error!void {
    var storage: std.heap.ArenaAllocator = .init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const root_norm = try check_windows_path(arena, config.root, null);
    _ = try check_windows_path(arena, config.home, root_norm);
    _ = try check_windows_path(arena, config.tmp, root_norm);
    _ = try check_windows_path(
        arena,
        config.state_dir,
        if (config.separate_state_root) null else root_norm,
    );
    if (config.project) |proj| _ = try check_windows_path(arena, proj, root_norm);
    for (config.extra_paths) |p| _ = try check_windows_path(arena, p, root_norm);
}

/// Build a fresh, verified `Environ.Map` for an isolated child process. Never clones the parent
/// environment and never copies `YMIR_STATE_DB` or `YMIR_PROC_OWNER`.
pub fn build_isolated_env(
    gpa: Allocator,
    io: Io,
    config: IsolatedEnv,
) Error!std.process.Environ.Map {
    for (config.extra_env) |pair| {
        if (is_forbidden_extra_key(pair.name)) return error.ForbiddenEnvVar;
    }
    if (comptime state_paths.Os.native == .windows) {
        try check_windows_isolated(gpa, config);
    } else {
        var paths_buf: [PATHS_MAX][]const u8 = undefined;
        var count: usize = 0;
        paths_buf[count] = config.home;
        count += 1;
        paths_buf[count] = config.tmp;
        count += 1;
        if (!config.separate_state_root) {
            paths_buf[count] = config.state_dir;
            count += 1;
        }
        if (count + config.extra_paths.len > PATHS_MAX) return error.TooManyPaths;
        for (config.extra_paths) |p| {
            paths_buf[count] = p;
            count += 1;
        }
        try check(gpa, io, .{
            .root = config.root,
            .project = config.project,
            .paths = paths_buf[0..count],
        }, null);
        if (config.separate_state_root) {
            try check(gpa, io, .{ .root = config.state_dir }, null);
        }
    }

    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    try env.put("PATH", config.path);
    try env.put("HOME", config.home);
    try env.put("TMPDIR", config.tmp);
    try env.put(state_paths.STATE_ENV, config.state_dir);
    var pid_buf: [24]u8 = undefined;
    const harness_val = if (config.harness) |h|
        (if (h.len > 0) h else default_harness_value(&pid_buf))
    else
        default_harness_value(&pid_buf);
    try env.put(HARNESS_ENV, harness_val);
    if (config.synthetic_owner) |owner| {
        if (owner.len > 0) try env.put(OWNER_ENV, owner);
    }
    if (comptime state_paths.Os.native == .windows) {
        try env.put("USERPROFILE", config.home);
        try env.put("LOCALAPPDATA", config.home);
        try env.put("APPDATA", config.home);
        try env.put("TEMP", config.tmp);
        try env.put("TMP", config.tmp);
    }
    for (config.extra_env) |pair| {
        try env.put(pair.name, pair.value);
    }
    return env;
}

/// Spawn a child process with a freshly built, `safe_root.check`-verified environment.
pub fn spawn_isolated(
    gpa: Allocator,
    io: Io,
    env_config: IsolatedEnv,
    options: IsolatedSpawnOptions,
) (Error || std.process.SpawnError)!std.process.Child {
    var env = try build_isolated_env(gpa, io, env_config);
    defer env.deinit();
    return std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = &env,
        .stdin = options.stdin,
        .stdout = options.stdout,
        .stderr = options.stderr,
        .pgid = options.pgid,
        .create_no_window = options.create_no_window,
    });
}

/// Run a child process to completion with a freshly built, `safe_root.check`-verified environment.
pub fn run_isolated(
    gpa: Allocator,
    io: Io,
    env_config: IsolatedEnv,
    options: IsolatedRunOptions,
) (Error || std.process.RunError)!std.process.RunResult {
    var env = try build_isolated_env(gpa, io, env_config);
    defer env.deinit();
    return std.process.run(gpa, io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = &env,
        .stdout_limit = options.stdout_limit,
        .stderr_limit = options.stderr_limit,
        .timeout = options.timeout,
    });
}

/// Run `git` with a clean environment (never inherits `YMIR_*` state variables). Intended for
/// pure-git test fixture setup where `argv[0]` is fixed to `git`.
pub fn run_git(
    gpa: Allocator,
    io: Io,
    options: GitRunOptions,
) (Error || std.process.RunError)!std.process.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    const git_exe: []const u8 = if (comptime state_paths.Os.native == .windows)
        "git"
    else
        "/usr/bin/git";
    try argv.append(gpa, git_exe);
    try argv.appendSlice(gpa, options.args);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    if (comptime state_paths.Os.native == .windows) {
        if (options.home) |h| {
            try env.put("HOME", h);
            try env.put("USERPROFILE", h);
        }
    } else {
        try env.put("PATH", DEFAULT_PATH);
        try env.put("HOME", options.home orelse TEMP_BASE);
        try env.put("TMPDIR", TEMP_BASE);
    }
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    return std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = options.cwd,
        .environ_map = &env,
        .stdout_limit = options.stdout_limit,
        .stderr_limit = options.stderr_limit,
        .timeout = options.timeout,
    });
}

/// A private root with ready `home`, `tmp`, and `state_dir` subdirectories for isolated spawns.
pub const IsolatedRoot = struct {
    root: []u8,
    home: []u8,
    tmp: []u8,
    state_dir: []u8,

    /// Create under the system temp folder (`/private/tmp` or `/tmp` on POSIX).
    pub fn create(gpa: Allocator, io: Io) Error!IsolatedRoot {
        const root = try create_in_temp(gpa, io);
        errdefer {
            Io.Dir.cwd().deleteTree(io, root) catch |err|
                std.log.warn("safe-root: removing {s}: {t}", .{ root, err });
            gpa.free(root);
        }
        return finish_root(gpa, io, root);
    }

    /// Create under the user's cache folder (owner-only ancestors, outside `/tmp`, `~/.ymir`, and
    /// any git repository), for tests whose consent stores refuse `/tmp`.
    pub fn create_private(gpa: Allocator, io: Io) Error!IsolatedRoot {
        const root = try create_private_state_root(gpa, io);
        errdefer {
            Io.Dir.cwd().deleteTree(io, root) catch |err|
                std.log.warn("safe-root: removing {s}: {t}", .{ root, err });
            gpa.free(root);
        }
        return finish_root(gpa, io, root);
    }

    pub fn env(r: *const IsolatedRoot) IsolatedEnv {
        return .{
            .root = r.root,
            .home = r.home,
            .tmp = r.tmp,
            .state_dir = r.state_dir,
        };
    }

    pub fn deinit(r: *IsolatedRoot, gpa: Allocator, io: Io) void {
        Io.Dir.cwd().deleteTree(io, r.root) catch |err|
            std.log.warn("safe-root: removing {s}: {t}", .{ r.root, err });
        gpa.free(r.state_dir);
        gpa.free(r.tmp);
        gpa.free(r.home);
        gpa.free(r.root);
        r.* = undefined;
    }

    fn finish_root(gpa: Allocator, io: Io, root: []u8) Error!IsolatedRoot {
        const sep: u8 = state_paths.Os.native.separator();
        const home = try gpa.print("{s}{c}h", .{ root, sep });
        errdefer gpa.free(home);
        // Nest `tmp` one level deeper (`t/T`) so macOS sandbox profiles granting `dirname(TMPDIR)`
        // never widen writes onto `root`, `home`, or `state_dir`.
        const tmp_parent = try gpa.print("{s}{c}t", .{ root, sep });
        defer gpa.free(tmp_parent);
        const tmp = try gpa.print("{s}{c}T", .{ tmp_parent, sep });
        errdefer gpa.free(tmp);
        const state_dir = try gpa.print("{s}{c}s", .{ root, sep });
        errdefer gpa.free(state_dir);
        const perms: Io.File.Permissions =
            if (comptime state_paths.Os.native == .windows) .default_dir else .fromMode(0o700);
        for ([_][]const u8{ home, tmp_parent, tmp, state_dir }) |dir| {
            Io.Dir.createDirAbsolute(io, dir, perms) catch return error.CannotCreateRoot;
        }
        return .{
            .root = root,
            .home = home,
            .tmp = tmp,
            .state_dir = state_dir,
        };
    }
};

fn create_in_temp(gpa: Allocator, io: Io) Error![]u8 {
    if (comptime state_paths.Os.native != .windows) {
        return create(gpa, io, null);
    }
    const base = state_paths.windows_folders.local_app_data(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CannotCreateRoot,
    };
    defer gpa.free(base);
    const temp_base = try gpa.print("{s}\\Temp", .{base});
    defer gpa.free(temp_base);
    Io.Dir.cwd().createDirPath(io, temp_base) catch return error.CannotCreateRoot;
    for (0..8) |_| {
        var random: [8]u8 = undefined;
        io.randomSecure(&random) catch return error.CannotCreateRoot;
        const name = std.fmt.bytesToHex(random, .lower);
        const path = try gpa.print("{s}\\yr_{s}", .{ temp_base, &name });
        errdefer gpa.free(path);
        Io.Dir.createDirAbsolute(io, path, .default_dir) catch |err| switch (err) {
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

/// Create an owner-only private root outside `/tmp`, `~/.ymir`, and any git repository
/// (under `<account_home>/.cache/ymir-test`), suitable for consent-store tests.
pub fn create_private_state_root(gpa: Allocator, io: Io) Error![]u8 {
    if (comptime state_paths.Os.native == .windows) return create_in_temp(gpa, io);
    const home = state_paths.account_home(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoAccountHome,
    };
    defer gpa.free(home);
    const cache = try gpa.print("{s}/.cache", .{home});
    defer gpa.free(cache);
    const base = try gpa.print("{s}/ymir-test", .{cache});
    defer gpa.free(base);
    try check(gpa, io, .{ .root = cache, .paths = &.{base} }, null);
    Io.Dir.createDirAbsolute(io, cache, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.CannotCreateRoot,
    };
    Io.Dir.createDirAbsolute(io, base, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.CannotCreateRoot,
    };
    for (0..8) |_| {
        var random: [8]u8 = undefined;
        io.randomSecure(&random) catch return error.CannotCreateRoot;
        const name = std.fmt.bytesToHex(random, .lower);
        const path = try gpa.print("{s}/ys_{s}", .{ base, &name });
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
    if (!result.term.eql(.success)) return error.CannotCreateRoot;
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
    if (!result.term.eql(.success)) {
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

/// Find the checkout root above the current working directory so tests never touch the live
/// project's `.ymir/local`. Prefers the main `.git` directory over a nested worktree pointer.
fn live_project_root(arena: Allocator, io: Io) Error!?[]const u8 {
    const cwd = Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var dir: []const u8 = cwd;
    var worktree: ?[]const u8 = null;
    for (0..STEPS_MAX) |_| {
        if (git_kind(io, dir) catch null) |kind| switch (kind) {
            .directory => return dir,
            .file => if (worktree == null) {
                worktree = dir;
            },
            else => {},
        };
        const up = parent(dir) orelse break;
        if (same(up, dir)) break;
        dir = up;
    }
    return worktree;
}

const Policy = struct {
    raw_live_state: []const u8 = "",
    live_state: []const u8 = "",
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
        if (try live_project_root(arena, io)) |project| {
            policy.raw_live_state = try arena.print("{s}{s}", .{ project, PROJECT_STATE });
            const config_path = try arena.print("{s}/{s}", .{ project, state_paths.STATE_FOLDER });
            const config = try policy.resolve(arena, io, config_path);
            policy.live_state = try arena.print("{s}/local", .{config});
        }
        return policy;
    }

    fn deny(policy: Policy, path: []const u8) Error!void {
        if (protected_prefix(path, policy.raw_live_state)) return error.LiveProjectState;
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

fn test_live_project(arena: Allocator) ![]const u8 {
    return (try live_project_root(arena, test_io)) orelse error.TestExpectedLiveProject;
}

test "safe-root: refuse the live project state without opening it" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    var state: std.heap.ArenaAllocator = .init(test_gpa);
    defer state.deinit();
    const arena = state.allocator();
    const live_state = try arena.print("{s}{s}", .{ try test_live_project(arena), PROJECT_STATE });
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = live_state,
    }, null));
}

test "safe-root: refuse the live project temporary folder" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    var state: std.heap.ArenaAllocator = .init(test_gpa);
    defer state.deinit();
    const arena = state.allocator();
    const live_tmp = try arena.print(
        "{s}{s}/tmp",
        .{ try test_live_project(arena), PROJECT_STATE },
    );
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = live_tmp,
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
    var arena_state: std.heap.ArenaAllocator = .init(test_gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const live_data_tmp = try arena.print(
        "{s}{s}{s}/tmp",
        .{ MAC_DATA_VOLUME, try test_live_project(arena), PROJECT_STATE },
    );
    try testing.expectError(error.LiveProjectState, check(test_gpa, test_io, .{
        .root = live_data_tmp,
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
    var state: std.heap.ArenaAllocator = .init(test_gpa);
    defer state.deinit();
    const arena = state.allocator();
    const live_tmp = try arena.print(
        "{s}{s}/tmp",
        .{ try test_live_project(arena), PROJECT_STATE },
    );
    try expect_link_refused(live_tmp, error.LiveProjectState);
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
    var state: std.heap.ArenaAllocator = .init(test_gpa);
    defer state.deinit();
    const arena = state.allocator();
    const live_config = try arena.print(
        "{s}/{s}",
        .{ try test_live_project(arena), state_paths.STATE_FOLDER },
    );
    const root = try test_root();
    defer remove_test_root(root);
    try init_git(test_gpa, test_io, root, root);
    const link = try test_gpa.print("{s}/.ymir", .{root});
    defer test_gpa.free(link);
    try Io.Dir.symLinkAbsolute(test_io, live_config, link, .{ .is_directory = true });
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

test "safe-root: build_isolated_env sets vars and rejects forbidden extras" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    var iso = try IsolatedRoot.create(test_gpa, test_io);
    defer iso.deinit(test_gpa, test_io);

    var env = try build_isolated_env(test_gpa, test_io, .{
        .root = iso.root,
        .home = iso.home,
        .tmp = iso.tmp,
        .state_dir = iso.state_dir,
        .extra_env = &.{.{ .name = "YMIR_TEST_MARK", .value = "yes" }},
    });
    defer env.deinit();
    try testing.expectEqualStrings(DEFAULT_PATH, env.get("PATH").?);
    try testing.expectEqualStrings(iso.home, env.get("HOME").?);
    try testing.expectEqualStrings(iso.tmp, env.get("TMPDIR").?);
    try testing.expectEqualStrings(iso.state_dir, env.get(state_paths.STATE_ENV).?);
    try testing.expect(env.get(HARNESS_ENV) != null and env.get(HARNESS_ENV).?.len > 0);
    try testing.expectEqualStrings("yes", env.get("YMIR_TEST_MARK").?);
    try testing.expectEqual(@as(?[]const u8, null), env.get(STATE_DB_ENV));
    try testing.expectEqual(@as(?[]const u8, null), env.get(OWNER_ENV));

    // Forbidden variables in extra_env must be refused (case-insensitively).
    const bad_keys = [_][]const u8{
        STATE_DB_ENV, OWNER_ENV, "ymir_state_db", "YMIR_STATE_DIR", "HOME", "PATH",
    };
    for (bad_keys) |bad_key| {
        try testing.expectError(error.ForbiddenEnvVar, build_isolated_env(test_gpa, test_io, .{
            .root = iso.root,
            .home = iso.home,
            .tmp = iso.tmp,
            .state_dir = iso.state_dir,
            .extra_env = &.{.{ .name = bad_key, .value = "x" }},
        }));
    }

    // Real account .ymir as state_dir must be refused both inside root and separately.
    const account = try state_paths.account_home(test_gpa);
    defer test_gpa.free(account);
    const real_state = try test_gpa.print("{s}/.ymir", .{account});
    defer test_gpa.free(real_state);
    try testing.expectError(error.RealHomeState, build_isolated_env(test_gpa, test_io, .{
        .root = iso.root,
        .home = iso.home,
        .tmp = iso.tmp,
        .state_dir = real_state,
    }));
    try testing.expectError(error.RealHomeState, build_isolated_env(test_gpa, test_io, .{
        .root = iso.root,
        .home = iso.home,
        .tmp = iso.tmp,
        .state_dir = real_state,
        .separate_state_root = true,
    }));

    // Outside root is refused unless separate_state_root is explicitly requested and safe.
    const outside = try create_private_state_root(test_gpa, test_io);
    defer remove_test_root(outside);
    try testing.expectError(error.OutsideTestRoot, build_isolated_env(test_gpa, test_io, .{
        .root = iso.root,
        .home = iso.home,
        .tmp = iso.tmp,
        .state_dir = outside,
    }));
    var separate = try build_isolated_env(test_gpa, test_io, .{
        .root = iso.root,
        .home = iso.home,
        .tmp = iso.tmp,
        .state_dir = outside,
        .separate_state_root = true,
    });
    defer separate.deinit();
    try testing.expectEqualStrings(outside, separate.get(state_paths.STATE_ENV).?);
}

test "safe-root: run_isolated spawns with fresh environment and strips parent state vars" {
    // skip: requires POSIX (not supported on Windows).
    if (state_paths.Os.native == .windows) return error.SkipZigTest;
    var iso = try IsolatedRoot.create(test_gpa, test_io);
    defer iso.deinit(test_gpa, test_io);
    const cmd = "printf '%s|%s|%s|%s' \"$HOME\" \"$YMIR_STATE_DIR\"" ++
        " \"$YMIR_STATE_DB\" \"$YMIR_PROC_OWNER\"";
    const res = try run_isolated(test_gpa, test_io, iso.env(), .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    defer test_gpa.free(res.stdout);
    defer test_gpa.free(res.stderr);
    try testing.expect(res.term.eql(.success));
    const expected = try test_gpa.print("{s}|{s}||", .{ iso.home, iso.state_dir });
    defer test_gpa.free(expected);
    try testing.expectEqualStrings(expected, res.stdout);
}
