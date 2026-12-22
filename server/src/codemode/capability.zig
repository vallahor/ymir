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
const harness_catalog = @import("../harness/catalog.zig");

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
    const name = try floor_name(arena, profile, abs) orelse return "";
    return arena.print(FLOOR_LINE, .{ try display(arena, profile, path), name });
}

/// The homes the floor of home secrets is checked under, in lower case: as written and real
/// (a linked home, or macOS `/var` under `/private/var`); "" for an absent one.
fn home_lows(arena: Allocator, profile: Profile) Allocator.Error![2][]const u8 {
    if (profile.home.len == 0) return .{ "", "" };
    const lexical = try absolute(arena, profile, profile.home);
    const real = real_of(arena, profile, lexical) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathUnresolved, error.NotAbsolute => lexical,
    };
    return .{
        try std.ascii.allocLowerString(arena, lexical),
        try std.ascii.allocLowerString(arena, real),
    };
}

/// The floor secret `abs` names under either home, else null.
fn floor_in(
    arena: Allocator,
    homes: [2][]const u8,
    abs: []const u8,
) Allocator.Error!?[]const u8 {
    if (homes[0].len == 0) return null;
    const low = try std.ascii.allocLowerString(arena, abs);
    for (homes) |home_low| {
        if (try policy_check.secret_name(arena, home_low, low)) |name| return name;
    }
    return null;
}

/// Folders under the home, in lower case, that hold the login databases of the system, of
/// browsers, of mail programs and of password managers. A search reads binary files, so it must
/// not open them.
const CREDENTIAL_STORES = [_][]const u8{
    // macOS.
    "library/keychains",
    "library/cookies",
    "library/httpstorages",
    "library/accounts",
    "library/webkit",
    "library/safari",
    "library/thunderbird",
    "library/containers/com.apple.safari",
    "library/containers/com.1password",
    "library/containers/com.bitwarden",
    "library/group containers/2bua8c4s2c.com.1password",
    "library/application support/google/chrome",
    "library/application support/chromium",
    "library/application support/bravesoftware",
    "library/application support/microsoft edge",
    "library/application support/arc",
    "library/application support/vivaldi",
    "library/application support/firefox",
    "library/application support/com.operasoftware",
    "library/application support/orion",
    "library/application support/zen",
    "library/application support/librewolf",
    "library/application support/1password",
    "library/application support/bitwarden",
    "library/application support/keepassxc",
    // Linux.
    ".config/google-chrome",
    ".config/chromium",
    ".config/bravesoftware",
    ".config/microsoft-edge",
    ".config/vivaldi",
    ".config/opera",
    ".config/1password",
    ".config/bitwarden",
    ".config/keepassxc",
    ".cache/keepassxc",
    ".mozilla",
    ".librewolf",
    ".zen",
    ".thunderbird",
    ".pki/nssdb",
    ".local/share/keyrings",
    ".local/share/kwalletd",
    "snap/firefox",
    "snap/chromium",
    "snap/brave",
    "snap/opera",
    "snap/thunderbird",
    "snap/bitwarden",
    "snap/keepassxc",
    ".var/app/org.mozilla",
    ".var/app/org.chromium",
    ".var/app/com.google.chrome",
    ".var/app/com.brave.browser",
    ".var/app/com.microsoft.edge",
    ".var/app/com.vivaldi",
    ".var/app/com.opera",
    ".var/app/io.gitlab.librewolf",
    ".var/app/app.zen_browser",
    ".var/app/com.bitwarden",
    ".var/app/com.onepassword",
    ".var/app/org.keepassxc",
    // Windows.
    "appdata/local/google/chrome",
    "appdata/local/chromium",
    "appdata/local/bravesoftware",
    "appdata/local/microsoft/edge",
    "appdata/local/vivaldi",
    "appdata/local/opera software",
    "appdata/local/packages/thebrowsercompany.arc",
    "appdata/local/1password",
    "appdata/local/keepassxc",
    "appdata/local/microsoft/credentials",
    "appdata/local/microsoft/vault",
    "appdata/roaming/mozilla",
    "appdata/roaming/opera software",
    "appdata/roaming/librewolf",
    "appdata/roaming/zen",
    "appdata/roaming/thunderbird",
    "appdata/roaming/bitwarden",
    "appdata/roaming/keepassxc",
    "appdata/roaming/microsoft/credentials",
    "appdata/roaming/microsoft/protect",
    "appdata/roaming/microsoft/vault",
    "appdata/roaming/microsoft/systemcertificates",
};

/// Whether the lower case path `low` is in a credential store of one of `homes`, or in the
/// keychain folder of the system.
fn credential_store(homes: [2][]const u8, low: []const u8) bool {
    if (SandboxProfile.in_tree(low, "/library/keychains")) return true;
    for (homes) |home| {
        if (home.len == 0 or !SandboxProfile.in_tree(low, home)) continue;
        const rest = std.mem.trimStart(u8, low[home.len..], "/\\");
        for (CREDENTIAL_STORES) |store| {
            if (rest.len < store.len or !same_path(rest[0..store.len], store)) continue;
            // A channel or a package adds a suffix: `chrome beta`, `google-chrome-beta`.
            if (rest.len == store.len) return true;
            if (std.mem.findScalar(u8, "/\\ -_.", rest[store.len]) != null) return true;
        }
    }
    return false;
}

fn same_path(path: []const u8, store: []const u8) bool {
    for (path, store) |a, b| {
        if (a != b and !(b == '/' and is_separator(a))) return false;
    }
    return true;
}

fn is_separator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

/// The floor secret the real path `abs` names, else null.
fn floor_name(arena: Allocator, profile: Profile, abs: []const u8) Allocator.Error!?[]const u8 {
    return floor_in(arena, try home_lows(arena, profile), abs);
}

/// The in-process check of a harness file tool call (`kind` with `args_json`): its `path` and
/// `paths` are read (read, grep, find, ls) or written (write, edit). The refusal line, or null
/// when allowed; bash and powershell run under the OS sandbox and are not checked here.
pub fn tool_refusal(
    arena: Allocator,
    profile: Profile,
    kind: harness_catalog.Kind,
    args_json: []const u8,
) Allocator.Error!?[]const u8 {
    const op: Op = switch (kind) {
        .read, .grep, .find, .ls => .read,
        .write, .edit => .write,
        .bash, .powershell => return null,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    const object: ?std.json.ObjectMap = if (parsed) |value| switch (value) {
        .object => |map| map,
        else => null,
    } else null;
    var has_path = false;
    if (object) |map| {
        if (map.get("path")) |value| switch (value) {
            .string => |path| if (path.len > 0) {
                has_path = true;
                const line = try check(arena, profile, op, path);
                if (line.len > 0) return line;
            },
            else => {},
        };
        if (map.get("paths")) |value| switch (value) {
            .array => |array| for (array.items) |item| switch (item) {
                .string => |path| if (path.len > 0) {
                    const line = try check(arena, profile, op, path);
                    if (line.len > 0) return line;
                },
                else => {},
            },
            else => {},
        };
    }
    // A read or search with no path reads the project root.
    if (op == .read and !has_path) {
        const line = try check(arena, profile, op, ".");
        if (line.len > 0) return line;
    }
    return null;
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

/// The per-file read filter of a search: the hide roots and the homes resolve once for the
/// whole call; each candidate is checked as written (with `..` resolved) and as its real path,
/// so a link or a `..` cannot reach a hidden file.
pub const ReadFilter = struct {
    /// Resolves the candidates.
    profile: Profile,
    /// The profile's hide trees as real paths.
    hide_roots: []const []const u8,
    /// The home as written and real, in lower case, for the floor; "": no floor check.
    homes: [2][]const u8,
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
        return .{
            .profile = profile,
            .hide_roots = roots.items,
            .homes = try home_lows(arena, profile),
            .policy = policy,
        };
    }

    /// Whether a search may read the absolute path `abs`: no `.env*` file, no hidden tree, no
    /// floor secret, no credential store, and the policy's read rules, on the path as written
    /// and on its real path. A path that does not resolve is not read.
    pub fn allows(
        filter: *const ReadFilter,
        arena: Allocator,
        abs: []const u8,
    ) Allocator.Error!bool {
        if (policy_rules.env_file(abs)) return false;
        const lexical = try absolute(arena, filter.profile, abs);
        const real = real_of(arena, filter.profile, lexical) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathUnresolved, error.NotAbsolute => return false,
        };
        for ([_][]const u8{ lexical, real }) |path| {
            if (!try filter.allows_path(arena, path)) return false;
        }
        // The system follows a link before the `..` after it; `lexical` does not.
        const io = filter.profile.io orelse return true;
        if (!paths.has_parent_step(abs)) return true;
        const opened = std.Io.Dir.cwd().realPathFileAlloc(io, abs, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        return filter.allows_path(arena, opened);
    }

    fn allows_path(
        filter: *const ReadFilter,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error!bool {
        if (policy_rules.env_file(path)) return false;
        for (filter.hide_roots) |root| {
            if (SandboxProfile.in_tree(path, root)) return false;
        }
        if (try floor_in(arena, filter.homes, path) != null) return false;
        const low = try std.ascii.allocLowerString(arena, path);
        if (credential_store(filter.homes, low)) return false;
        return if (filter.policy) |policy| policy.allows(arena, path) else true;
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
    const stores = [_][]const u8{
        "Library/Application Support/Google/Chrome Beta/Default/Login Data",
        ".config/google-chrome-unstable/Default/Login Data",
        "snap/firefox/common/.mozilla/firefox/x/logins.json",
        ".var/app/org.mozilla.firefox/x/key4.db",
        "AppData/Local/Google/Chrome SxS/User Data/Default/Login Data",
        "AppData/Roaming/Microsoft/Protect/S-1/key",
        ".thunderbird/x/logins.json",
    };
    for (stores) |store| {
        const path = try std.fs.path.join(arena, &.{ "/home/user", store });
        try std.testing.expect(!try filter.allows(arena, path));
    }
    try std.testing.expect(try filter.allows(arena, "/home/user/.config/operator/a.txt"));
    try std.testing.expect(try filter.allows(arena, "/repo/src/main.zig"));
    try std.testing.expect(try filter.allows(arena, "/repo/.env.example"));
}

test "capability: a direct file tool's paths meet the sandbox (read, search, write, edit)" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile: Profile = .{
        .cwd = "/repo",
        .home = "/home/user",
        .sandbox = .{
            .write_roots = &.{"/repo"},
            .hide = &.{.{ .path = "/repo/private", .tree = true }},
        },
        .on = true,
    };
    const refused = [_]struct { kind: harness_catalog.Kind, args: []const u8 }{
        .{ .kind = .read, .args = "{\"path\":\"private/key.pem\"}" },
        .{ .kind = .grep, .args = "{\"pattern\":\"x\",\"path\":\"private\"}" },
        .{ .kind = .ls, .args = "{\"path\":\"~/.ssh/id_rsa\"}" },
        .{ .kind = .find, .args = "{\"paths\":[\"src\",\"private/a\"]}" },
        .{ .kind = .write, .args = "{\"path\":\"/etc/hosts\",\"content\":\"x\"}" },
        .{ .kind = .edit, .args = "{\"path\":\"private/a\",\"old\":\"a\",\"new\":\"b\"}" },
    };
    for (refused) |case| {
        errdefer std.debug.print("allowed: {t} {s}\n", .{ case.kind, case.args });
        try std.testing.expect(try tool_refusal(arena, profile, case.kind, case.args) != null);
    }
    const allowed = [_]struct { kind: harness_catalog.Kind, args: []const u8 }{
        .{ .kind = .read, .args = "{\"path\":\"src/main.zig\"}" },
        .{ .kind = .grep, .args = "{\"pattern\":\"x\"}" },
        .{ .kind = .edit, .args = "{\"path\":\"src/a.zig\",\"old\":\"a\",\"new\":\"b\"}" },
        // The shells run under the OS sandbox itself.
        .{ .kind = .bash, .args = "{\"command\":\"cat private/key.pem\"}" },
    };
    for (allowed) |case| {
        errdefer std.debug.print("refused: {t} {s}\n", .{ case.kind, case.args });
        try std.testing.expect(try tool_refusal(arena, profile, case.kind, case.args) == null);
    }
}

test "capability: malformed extra fields or empty paths cannot bypass tool_refusal" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile: Profile = .{
        .cwd = "/repo",
        .home = "/home/user",
        .sandbox = .{
            .write_roots = &.{"/repo"},
            .hide = &.{.{ .path = "/repo/private", .tree = true }},
        },
        .on = true,
    };
    const refused = [_]struct { kind: harness_catalog.Kind, args: []const u8 }{
        .{ .kind = .write, .args = "{\"path\":\"/etc/hosts\",\"content\":\"x\",\"paths\":null}" },
        .{ .kind = .read, .args = "{\"path\":\"private/key.pem\",\"paths\":1}" },
        .{ .kind = .edit, .args = "{\"path\":\"private/a\",\"paths\":null}" },
        .{ .kind = .find, .args = "{\"paths\":[\"src\",1,\"private/a\"]}" },
    };
    for (refused) |case| {
        errdefer std.debug.print("allowed: {t} {s}\n", .{ case.kind, case.args });
        try std.testing.expect(try tool_refusal(arena, profile, case.kind, case.args) != null);
    }
    // Empty, non-string or unparsed paths on a read/search fall back to ".", so a hidden cwd fails.
    var hidden_cwd = profile;
    hidden_cwd.cwd = "/repo/private";
    const empty_reads = [_]struct { kind: harness_catalog.Kind, args: []const u8 }{
        .{ .kind = .read, .args = "{\"path\":\"\"}" },
        .{ .kind = .ls, .args = "{\"path\":123}" },
        .{ .kind = .grep, .args = "{\"pattern\":\"x\",\"path\":\"\"}" },
        .{ .kind = .find, .args = "{\"paths\":[\"\"]}" },
        .{ .kind = .read, .args = "{\"path\":\"src/a.zig\",\"path\":\"private/key.pem\"}" },
        .{ .kind = .ls, .args = "not-json" },
        .{ .kind = .read, .args = "{\"paths\":[\"/repo/src\"]}" },
        .{ .kind = .ls, .args = "{\"path\":\"\",\"paths\":[\"/repo/src\"]}" },
    };
    for (empty_reads) |case| {
        errdefer std.debug.print("allowed: {t} {s}\n", .{ case.kind, case.args });
        try std.testing.expect(try tool_refusal(arena, hidden_cwd, case.kind, case.args) != null);
    }
}

test "capability: links, `..` and a linked home cannot reach a hidden path or a home secret" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "real_home/.ssh");
    try tmp.dir.createDirPath(io, "repo/private");
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "real_home/.ssh/id_rsa", .data = "k" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/private/a.txt", .data = "p" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/main.zig", .data = "m" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.env", .data = "E=1" });
    try tmp.dir.symLink(io, "real_home", "home", .{ .is_directory = true });
    try tmp.dir.symLink(io, ".env", "repo/innocent.txt", .{});
    try tmp.dir.symLink(io, "private", "repo/view", .{ .is_directory = true });
    // `out/../.ssh/id_rsa` is `repo/.ssh/id_rsa` by name, and the key by the link.
    try tmp.dir.createDirPath(io, "real_home/docs");
    try tmp.dir.symLink(io, "../real_home/docs", "repo/out", .{ .is_directory = true });
    const top = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const repo = try std.fs.path.join(arena, &.{ top, "repo" });
    const roots = [_][]const u8{repo};
    const hide = [_]SandboxProfile.Hide{.{
        .path = try std.fs.path.join(arena, &.{ repo, "private" }),
        .tree = true,
    }};
    // The home is a link: its secrets are under the real folder.
    const profile: Profile = .{
        .cwd = repo,
        .io = io,
        .home = try std.fs.path.join(arena, &.{ top, "home" }),
        .sandbox = .{ .write_roots = &roots, .hide = &hide },
        .on = true,
    };
    const real_key = try std.fs.path.join(arena, &.{ top, "real_home", ".ssh", "id_rsa" });
    try std.testing.expect((try check(arena, profile, .read, real_key)).len > 0);
    try std.testing.expect((try check(arena, profile, .read, "view/a.txt")).len > 0);
    try std.testing.expect((try check(arena, profile, .read, "src/../private/a.txt")).len > 0);
    try std.testing.expectEqualStrings("", try check(arena, profile, .read, "src/main.zig"));

    const filter: ReadFilter = try .init(arena, profile, null);
    const denied = [_][]const u8{
        "innocent.txt",       "view/a.txt", "src/../private/a.txt", "src/../.env",
        "out/../.ssh/id_rsa",
    };
    for (denied) |rel| {
        errdefer std.debug.print("allowed: {s}\n", .{rel});
        const abs = try std.fs.path.join(arena, &.{ repo, rel });
        try std.testing.expect(!try filter.allows(arena, abs));
    }
    try std.testing.expect(!try filter.allows(arena, real_key));
    const main_zig = try std.fs.path.join(arena, &.{ repo, "src", "main.zig" });
    try std.testing.expect(try filter.allows(arena, main_zig));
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
