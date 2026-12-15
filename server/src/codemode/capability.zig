//! The capability check of codemode's in-process effects. Bash runs under the OS sandbox; a
//! script's Lua and the native file tools run in this process, so their paths are checked here
//! against the profile bash gets now and the floor of hard locks. A check gives "" (allowed) or
//! the line the refused call gets. With the policy and the sandbox both off, the catalog gives
//! no `Access` and no check runs.
//!
//! - read: no hidden path (the profile's hide list, the floor of home secrets).
//! - write: no hidden path; with the sandbox on, only where the profile lets bash write.
//! - process: it runs as bash, under bash's checks and the OS sandbox: allowed here.
//! - env: no credential name: a word of `START_SECRET_WORDS` as a whole part of the name or
//!   the end of one (GITHUB_TOKEN, APIKEY, DB_PASSWORD; not KEYBOARD or GIT_AUTHOR_NAME).
const std = @import("std");
const Allocator = std.mem.Allocator;
const SandboxProfile = @import("../sandbox/profile.zig");
const paths = @import("../platform/paths.zig");
const policy_check = @import("../policy/check.zig");
const policy_rules = @import("../policy/rules.zig");
const runner_module = @import("../runner/runner.zig");
const coordination = @import("../runner/coordination.zig");
const support_io = @import("../lua/support/io.zig");

pub const Op = support_io.CapOp;

pub const FLOOR_LINE = "ymir: {s} is hidden by the sandbox ({s}); no tool and no script " ++
    "reads or writes it.\n";
pub const WRITE_LINE = "ymir: the OS sandbox profile refuses this write ({s}). Lua and the " ++
    "file tools in codemode may write only where bash may: the project, its worktrees, the " ++
    "temp dir and tool caches. Do not retry the same way: work inside the project, or ask " ++
    "the user to turn the sandbox off (Settings → Security → OS sandbox).\n";
pub const UNRESOLVED_LINE = "ymir: the sandbox cannot resolve this path; no file access is " ++
    "allowed.\n";
pub const ENV_LINE = "ymir: os.getenv({s}) is refused: the name looks like a credential " ++
    "(it holds KEY, TOKEN, SECRET or the like), and codemode does not read credentials.\n";

/// What a path check reads.
pub const Profile = struct {
    /// A relative path resolves here.
    cwd: []const u8,
    /// Real paths and the folder display; null: paths stay as they are written.
    io: ?std.Io = null,
    /// The profile bash gets now; null: no hide list and no write trees.
    sandbox: ?SandboxProfile = null,
    /// The OS sandbox setting is on: writes only where the profile lets bash write.
    on: bool = false,
    /// The user's home for the floor of home secrets; "": no floor check.
    home: []const u8 = "",
};

/// The policy's read check of one absolute path, for a search that lists many files.
pub const ReadCheck = struct {
    context: *anyopaque,
    allows_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error!bool,

    pub fn allows(check_: ReadCheck, arena: Allocator, path: []const u8) Allocator.Error!bool {
        return check_.allows_fn(check_.context, arena, path);
    }
};

/// The check of `op` on `arg`: a path (read, write), a command (process) or a name (env).
/// Gives "" when allowed, else the refusal line.
pub fn check(
    arena: Allocator,
    profile: Profile,
    op: Op,
    arg: []const u8,
) Allocator.Error![]const u8 {
    return check_path_or_name(arena, profile, op, arg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathUnresolved, error.NotAbsolute => UNRESOLVED_LINE,
    };
}

fn check_path_or_name(
    arena: Allocator,
    profile: Profile,
    op: Op,
    arg: []const u8,
) SandboxProfile.PathError![]const u8 {
    return switch (op) {
        .read => hidden(arena, profile, arg, try real_of(arena, profile, arg)),
        .write => write(arena, profile, arg),
        .process => "",
        .env => check_env(arena, arg),
    };
}

/// `path` as an absolute, lexically clean path: `~` is the home, a relative path is under cwd.
/// Its symlinks stay.
pub fn absolute(arena: Allocator, profile: Profile, path: []const u8) Allocator.Error![]const u8 {
    const given = std.mem.trim(u8, path, &std.ascii.whitespace);
    return paths.tool_path(arena, profile.cwd, profile.home, given);
}

/// `absolute` with its symlinks resolved when the profile has I/O.
fn real_of(
    arena: Allocator,
    profile: Profile,
    path: []const u8,
) SandboxProfile.PathError![]const u8 {
    if (std.mem.findScalar(u8, path, 0) != null) return error.PathUnresolved;
    const full = try absolute(arena, profile, path);
    const io = profile.io orelse return full;
    if (full.len >= std.fs.max_path_bytes) return error.PathUnresolved;
    return SandboxProfile.resolve_following_path(arena, io, full);
}

/// `path` as a tool shows it: relative to cwd inside it.
fn display(arena: Allocator, profile: Profile, path: []const u8) Allocator.Error![]const u8 {
    const io = profile.io orelse return path;
    return coordination.path_display(arena, io, profile.cwd, path);
}

/// The refusal of a hidden path: the profile's hide list and the floor name the tree.
fn hidden(
    arena: Allocator,
    profile: Profile,
    path: []const u8,
    abs: []const u8,
) SandboxProfile.PathError![]const u8 {
    if (profile.sandbox) |sandbox| for (sandbox.hide) |item| {
        if (!SandboxProfile.in_tree(abs, try real_of(arena, profile, item.path))) continue;
        return arena.print(FLOOR_LINE, .{ try display(arena, profile, path), item.path });
    };
    if (profile.home.len == 0) return "";
    const low = try std.ascii.allocLowerString(arena, abs);
    const home_low = try std.ascii.allocLowerString(arena, profile.home);
    const name = try policy_check.secret_name(arena, home_low, low) orelse return "";
    return arena.print(FLOOR_LINE, .{ try display(arena, profile, path), name });
}

/// A write (create, change, remove or rename) of `path`.
fn write(arena: Allocator, profile: Profile, path: []const u8) SandboxProfile.PathError![]const u8 {
    const abs = try real_of(arena, profile, path);
    const refusal = try hidden(arena, profile, path, abs);
    if (refusal.len > 0) return refusal;
    if (!profile.on) return "";
    const sandbox = profile.sandbox orelse return "";
    if (sandbox.writable(abs)) return "";
    return arena.print(WRITE_LINE, .{try display(arena, profile, abs)});
}

/// The per-file read filter of a search: the hide roots resolve once for the whole call.
pub const ReadFilter = struct {
    /// The profile's hide trees as real paths.
    hide_roots: []const []const u8,
    /// The home in lower case for the floor; "": no floor check.
    home_low: []const u8,
    /// The policy's read check; null: the policy is off.
    policy: ?ReadCheck,

    pub fn init(
        arena: Allocator,
        profile: Profile,
        policy: ?ReadCheck,
    ) Allocator.Error!ReadFilter {
        var roots: std.ArrayList([]const u8) = .empty;
        if (profile.sandbox) |sandbox| {
            try roots.ensureTotalCapacity(arena, sandbox.hide.len);
            for (sandbox.hide) |item| {
                const real = real_of(arena, profile, item.path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.PathUnresolved, error.NotAbsolute => item.path,
                };
                roots.appendAssumeCapacity(real);
            }
        }
        const home_low = if (profile.home.len == 0)
            ""
        else
            try std.ascii.allocLowerString(arena, profile.home);
        return .{ .hide_roots = roots.items, .home_low = home_low, .policy = policy };
    }

    /// Whether a search may read the absolute path `abs`: no `.env*` file, no hidden tree, no
    /// floor secret, and the policy's read rules.
    pub fn allows(
        filter: *const ReadFilter,
        arena: Allocator,
        abs: []const u8,
    ) Allocator.Error!bool {
        if (policy_rules.env_file(abs)) return false;
        for (filter.hide_roots) |root| {
            if (SandboxProfile.in_tree(abs, root)) return false;
        }
        if (filter.home_low.len > 0) {
            const low = try std.ascii.allocLowerString(arena, abs);
            if (try policy_check.secret_name(arena, filter.home_low, low) != null) return false;
        }
        const policy = filter.policy orelse return true;
        return policy.allows(arena, abs);
    }
};

/// Checks an `os.getenv` name: returns `""` when allowed, else the refusal line.
pub fn check_env(arena: Allocator, arg: []const u8) Allocator.Error![]const u8 {
    if (!try env_secret(arena, arg)) return "";
    var quoted: std.Io.Writer.Allocating = .init(arena);
    defer quoted.deinit();
    @import("../subagent/link.zig").quote_write(&quoted.writer, arg) catch
        return error.OutOfMemory;
    return arena.print(ENV_LINE, .{quoted.written()});
}

/// `name` holds a credential word as a whole part (between `_` or the ends) or at the end of a
/// part (with a plural S); a word with `_` (SESSION_ID) only as whole parts.
pub fn env_secret(arena: Allocator, name: []const u8) Allocator.Error!bool {
    const up = try std.ascii.allocUpperString(arena, name);
    const padded = try std.mem.concat(arena, u8, &.{ "_", up, "_" });
    for (runner_module.START_SECRET_WORDS) |word| {
        if (std.mem.findScalar(u8, word, '_') != null) {
            const whole = try std.mem.concat(arena, u8, &.{ "_", word, "_" });
            if (std.mem.find(u8, padded, whole) != null) return true;
            continue;
        }
        var parts = std.mem.splitScalar(u8, up, '_');
        while (parts.next()) |part| {
            if (std.mem.endsWith(u8, part, word)) return true;
            const plural = part.len > 0 and part[part.len - 1] == 'S';
            if (plural and std.mem.endsWith(u8, part[0 .. part.len - 1], word)) return true;
        }
    }
    return false;
}

// reference: src/cm_lib/capability_test.odin:32
test "codemode reference: credential environment names" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const credentials = [_][]const u8{
        "MY_API_KEY", "GITHUB_TOKEN", "APIKEY",       "DB_PASSWORD",  "AWS_SECRET_ACCESS_KEY",
        "OAUTH",      "TOKENS",       "X_SESSION_ID", "github_token",
    };
    for (credentials) |name| {
        const result = try check_env(arena, name);
        try std.testing.expect(result.len > 0);
    }
    const ordinary = [_][]const u8{
        "GIT_AUTHOR_NAME", "KEYBOARD", "PATH", "HOME", "SESSION", "TOKENIZER",
        "AUTHOR",          "KEYMAP",   "PASS",
    };
    for (ordinary) |name| {
        const result = try check_env(arena, name);
        try std.testing.expectEqualStrings("", result);
    }
}

test "capability: sandbox on with policy off refuses hidden reads and writes outside the roots" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile: Profile = .{
        .cwd = "/repo",
        .home = "/home/user",
        .sandbox = .{
            .write_roots = &.{ "/repo", "/tmp/ymir" },
            .hide = &.{.{ .path = "/repo/private", .tree = true }},
        },
        .on = true,
    };
    // Reads: the floor of home secrets and the hide list are refused.
    const refused_reads = [_][]const u8{
        "/home/user/.ssh/id_ed25519", "~/.aws/credentials", "/home/user/.ymir/env.local",
        "private/key.pem",
    };
    for (refused_reads) |path| {
        try std.testing.expect((try check(arena, profile, .read, path)).len > 0);
    }
    try std.testing.expectEqualStrings("", try check(arena, profile, .read, "src/main.zig"));
    try std.testing.expectEqualStrings("", try check(arena, profile, .read, "/etc/hosts"));
    // Writes (write, edit, remove, rename): only inside the write roots, never hidden.
    try std.testing.expectEqualStrings("", try check(arena, profile, .write, "src/main.zig"));
    try std.testing.expectEqualStrings("", try check(arena, profile, .write, "/tmp/ymir/a"));
    const outside = try check(arena, profile, .write, "/etc/hosts");
    try std.testing.expect(std.mem.startsWith(u8, outside, "ymir: the OS sandbox profile refuses"));
    try std.testing.expect((try check(arena, profile, .write, "~/.ssh/config")).len > 0);
    try std.testing.expect((try check(arena, profile, .write, "private/x")).len > 0);
    // The sandbox off (policy on): no write-root limit, the hide floor stays.
    var policy_only = profile;
    policy_only.on = false;
    try std.testing.expectEqualStrings("", try check(arena, policy_only, .write, "/etc/hosts"));
    try std.testing.expect((try check(arena, policy_only, .read, "~/.ssh/id_rsa")).len > 0);
}

test "capability: the search read filter skips .env, hide trees, home secrets and policy denials" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const DenySecrets = struct {
        fn allows(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error!bool {
            return !std.mem.startsWith(u8, path, "/repo/secrets/");
        }
    };
    var context: u8 = 0;
    const filter: ReadFilter = try .init(arena, .{
        .cwd = "/repo",
        .home = "/home/user",
        .sandbox = .{ .hide = &.{.{ .path = "/repo/private", .tree = true }} },
        .on = true,
    }, .{ .context = &context, .allows_fn = DenySecrets.allows });
    const denied = [_][]const u8{
        "/repo/.env",            "/repo/app/.env.local",        "/repo/private/a.txt",
        "/repo/secrets/key.txt", "/home/user/.aws/credentials", "/home/user/.ssh/id_rsa",
    };
    for (denied) |path| try std.testing.expect(!try filter.allows(arena, path));
    try std.testing.expect(try filter.allows(arena, "/repo/src/main.zig"));
    try std.testing.expect(try filter.allows(arena, "/repo/.env.example"));
}

test "capability: credential names are refused, other names are not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const denied = [_][]const u8{
        "GITHUB_TOKEN", "APIKEY", "DB_PASSWORD", "OAUTH", "TOKENS", "X_SESSION_ID",
    };
    for (denied) |n| try std.testing.expect(try env_secret(arena, n));
    const ok = [_][]const u8{
        "GIT_AUTHOR_NAME", "KEYBOARD", "AUTHOR", "KEYMAP", "TOKENIZER", "SESSION",
    };
    for (ok) |n| try std.testing.expect(!try env_secret(arena, n));
}
