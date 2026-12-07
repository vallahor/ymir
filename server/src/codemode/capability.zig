//! The capability check of codemode's io and os effects. Bash runs under the OS sandbox; a
//! script's Lua runs in this process, so its effects are checked here against the profile bash
//! gets now, the session's secrets and grants, and the floor of hard locks. A check gives ""
//! (allowed) or the line the refused call gets.
//!
//! - read: no hidden path (the profile's hide list, the floor, the detected secrets).
//! - write: no hidden path; with the sandbox on, only where the profile lets bash write.
//! - process: it runs as bash, under bash's checks and the OS sandbox: allowed here.
//! - env: no credential name: a word of `START_SECRET_WORDS` as a whole part of the name or
//!   the end of one (GITHUB_TOKEN, APIKEY, DB_PASSWORD; not KEYBOARD or GIT_AUTHOR_NAME).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const SandboxProfile = @import("../sandbox/profile.zig");
const secrets = @import("../platform/secrets.zig");
const paths = @import("../platform/paths.zig");
const policy_check = @import("../policy/check.zig");
const runner_module = @import("../runner/runner.zig");
const coordination = @import("../runner/coordination.zig");
const support_io = @import("../lua/support/io.zig");

pub const Op = support_io.CapOp;

pub const HIDDEN_LINE = "ymir: {s} is hidden by the sandbox (only its owner can read it); " ++
    "ask the user (ask_user) for the exact file, then try again: the user gets a card to " ++
    "allow it.\n";
pub const FLOOR_LINE = "ymir: {s} is hidden by the sandbox ({s}); no tool and no script " ++
    "reads or writes it.\n";
pub const WRITE_LINE = "ymir: the OS sandbox profile refuses this write ({s}). Lua in " ++
    "codemode may write only where bash may: the project, its worktrees, the temp dir and " ++
    "tool caches. Do not retry the same way: work inside the project, or ask the user to " ++
    "turn the sandbox off (Settings → Security → OS sandbox).\n";
pub const ENV_LINE = "ymir: os.getenv({s}) is refused: the name looks like a credential " ++
    "(it holds KEY, TOKEN, SECRET or the like), and codemode does not read credentials.\n";

/// What a check reads.
pub const Profile = struct {
    /// A relative path resolves here.
    cwd: []const u8,
    /// Real paths and the folder display; null: paths stay as they are written.
    io: ?std.Io = null,
    /// The profile bash gets now; null: no hide list and no write trees.
    sandbox: ?SandboxProfile = null,
    /// The OS sandbox setting is on: writes only where the profile lets bash write.
    on: bool = false,
    /// The session's secrets and grants, with `home`; an empty home: no secret check.
    policy: secrets.Policy = .{},
};

/// A refusal: "" none. `secret`: a detected secret the user may allow, else "".
pub const Refusal = struct { line: []const u8 = "", secret: []const u8 = "" };

/// The check of `op` on `arg`: a path (read, write), a command (process) or a name (env).
pub fn check(arena: Allocator, profile: Profile, op: Op, arg: []const u8) Allocator.Error!Refusal {
    return check_path_or_name(arena, profile, op, arg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathUnresolved, error.NotAbsolute => .{
            .line = "ymir: the sandbox cannot resolve this path; no file access is allowed.\n",
        },
    };
}

fn check_path_or_name(
    arena: Allocator,
    profile: Profile,
    op: Op,
    arg: []const u8,
) SandboxProfile.PathError!Refusal {
    switch (op) {
        .read => return hidden(arena, profile, arg, try real_of(arena, profile, arg)),
        .write => return write(arena, profile, arg),
        .process => return .{},
        .env => {
            if (!try env_secret(arena, arg)) return .{};
            var quoted: std.Io.Writer.Allocating = .init(arena);
            defer quoted.deinit();
            @import("../subagent/link.zig").quote_write(&quoted.writer, arg) catch
                return error.OutOfMemory;
            return .{ .line = try arena.print(ENV_LINE, .{quoted.written()}) };
        },
    }
}

/// `path` as an absolute, lexically clean path: `~` is the home, a relative path is under cwd.
/// Its symlinks stay.
pub fn absolute(arena: Allocator, profile: Profile, path: []const u8) Allocator.Error![]const u8 {
    const given = std.mem.trim(u8, path, &std.ascii.whitespace);
    return paths.tool_path(arena, profile.cwd, profile.policy.home, given);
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

/// The refusal of a hidden path: the profile's hide list and the floor name the tree; a
/// detected secret may be allowed by the user.
fn hidden(
    arena: Allocator,
    profile: Profile,
    path: []const u8,
    abs: []const u8,
) SandboxProfile.PathError!Refusal {
    if (profile.sandbox) |sandbox| for (sandbox.hide) |item| {
        if (!SandboxProfile.in_tree(abs, try real_of(arena, profile, item.path))) continue;
        const shown = try display(arena, profile, path);
        return .{ .line = try arena.print(FLOOR_LINE, .{ shown, item.path }) };
    };
    const home = profile.policy.home;
    if (home.len == 0) return .{};
    const low = try std.ascii.allocLowerString(arena, abs);
    const home_low = try std.ascii.allocLowerString(arena, home);
    if (try policy_check.secret_name(arena, home_low, low)) |name| {
        const shown = try display(arena, profile, path);
        return .{ .line = try arena.print(FLOOR_LINE, .{ shown, name }) };
    }
    const what = secrets.private_of(profile.io, profile.policy, abs) orelse return .{};
    return .{ .line = try arena.print(HIDDEN_LINE, .{what}), .secret = what };
}

/// A write (create, change, remove or rename) of `path`.
fn write(arena: Allocator, profile: Profile, path: []const u8) SandboxProfile.PathError!Refusal {
    const abs = try real_of(arena, profile, path);
    const refusal = try hidden(arena, profile, path, abs);
    if (refusal.line.len > 0) return refusal;
    if (!profile.on) return .{};
    const sandbox = profile.sandbox orelse return .{};
    if (sandbox.writable(abs)) return .{};
    return .{ .line = try arena.print(WRITE_LINE, .{try display(arena, profile, abs)}) };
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
    const profile: Profile = .{ .cwd = "" };
    const credentials = [_][]const u8{
        "MY_API_KEY", "GITHUB_TOKEN", "APIKEY",       "DB_PASSWORD",  "AWS_SECRET_ACCESS_KEY",
        "OAUTH",      "TOKENS",       "X_SESSION_ID", "github_token",
    };
    for (credentials) |name| {
        const result = try check(arena, profile, .env, name);
        try std.testing.expect(result.line.len > 0);
    }
    const ordinary = [_][]const u8{
        "GIT_AUTHOR_NAME", "KEYBOARD", "PATH", "HOME", "SESSION", "TOKENIZER",
    };
    for (ordinary) |name| {
        const result = try check(arena, profile, .env, name);
        try std.testing.expectEqualStrings("", result.line);
    }
}

test "capability: credential names are refused, other names are not" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const credentials = [_][]const u8{ "GITHUB_TOKEN", "APIKEY", "db_password", "AWS_SECRETS" };
    for (credentials ++ [_][]const u8{"SESSION_ID"}) |n| {
        try std.testing.expect(try env_secret(arena, n));
    }
    for ([_][]const u8{ "KEYBOARD", "GIT_AUTHOR_NAME", "HOME", "PATH", "SESSION" }) |n| {
        try std.testing.expect(!try env_secret(arena, n));
    }
    const refusal = try check(arena, .{ .cwd = "/w" }, .env, "GITHUB_TOKEN");
    try std.testing.expectEqualStrings(
        "ymir: os.getenv(\"GITHUB_TOKEN\") is refused: the name looks like a credential (it " ++
            "holds KEY, TOKEN, SECRET or the like), and codemode does not read credentials.\n",
        refusal.line,
    );
}

// reference: src/cm_lib/capability_test.odin:33
test "reference contract: capability credential names" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const profile: Profile = .{ .cwd = "" };
    const credentials = [_][]const u8{
        "MY_API_KEY", "GITHUB_TOKEN", "APIKEY",       "DB_PASSWORD",  "AWS_SECRET_ACCESS_KEY",
        "OAUTH",      "TOKENS",       "X_SESSION_ID", "github_token",
    };
    for (credentials) |name| {
        const refusal = try check(arena, profile, .env, name);
        try std.testing.expect(refusal.line.len != 0);
    }
    const other = [_][]const u8{
        "GIT_AUTHOR_NAME", "KEYBOARD", "PATH", "HOME", "SESSION", "TOKENIZER",
    };
    for (other) |name| {
        const refusal = try check(arena, profile, .env, name);
        try std.testing.expectEqualStrings("", refusal.line);
    }
}
