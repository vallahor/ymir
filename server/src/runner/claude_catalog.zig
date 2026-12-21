//! Claude Code's model list (design `dynamic-model-catalogs.md` 1.1): one stream-json child
//! answers the `initialize` control request with the models that `/model` shows for the
//! logged-in account. No user message goes out, so no model tokens are spent. Only `models`
//! and `account.tokenSource == "none"` are inspected: no account fields are stored or logged.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const model_catalog = @import("../catalog/model_catalog.zig");
const paths = @import("../platform/paths.zig");
const floor_paths = @import("../policy/layers.zig").floor_paths;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Profile = @import("../sandbox/profile.zig");
const seatbelt = @import("../sandbox/seatbelt.zig");
const bwrap = @import("../sandbox/bwrap.zig");
const McpServer = @import("../backend/mcp_server.zig");
const descriptor = @import("../backend/descriptor.zig");
const products = @import("../backend/products.zig");

/// The route id of the list and the name of its cache file.
pub const ROUTE = "claude-code";
/// The request id of the `initialize` control request.
pub const REQUEST_ID = "ymir_models";
pub const INITIALIZE_LINE = "{\"type\":\"control_request\",\"request_id\":\"" ++ REQUEST_ID ++
    "\",\"request\":{\"subtype\":\"initialize\"}}\n";
/// The flags after the executable: the stream-json form of a turn, without the turn's files.
pub const ARGS = [_][]const u8{
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
};
/// The time the child has to answer.
pub const TIMEOUT_MS: u32 = 30_000;
/// The bytes of one read step of the child's stdout.
const READ_STEP_BYTES = 4096;
/// Prefix of per-refresh private temp directories.
const TEMP_PREFIX = "ymir-claude-catalog-";
/// Stale temp directories older than this are swept at fetch start.
const STALE_TEMP_AGE_NS: i96 = 10 * std.time.ns_per_min;
/// Upper bound on directory entries inspected per stale-temp sweep.
const SWEEP_SCAN_MAX: u32 = 256;

pub const FetchError = error{ OutOfMemory, SpawnFailed, Timeout, BadOutput, NotLoggedIn };
pub const ProfileError = Allocator.Error || error{PathTooDeep};
pub const PrepareError = ProfileError || guard_module.SpawnError;

/// Paths that confine the Claude catalog refresh child inside the OS sandbox.
pub const SandboxContext = struct {
    /// User home folder for Claude's own trees (`products.CLAUDE_CODE.sandbox_trees`) and macOS
    /// login keychain read access.
    home: []const u8 = "",
    /// OS account home for hard-lock hides independent of `HOME`; empty skips the second home.
    account_home: []const u8 = "",
    /// Session project folder (hidden with its git top and main checkout).
    project: []const u8 = "",
    /// Ymir state folder (hidden).
    ymir_home: []const u8 = "",
    /// Parent folder for the child's private 0700 temp directory; empty uses `TMPDIR` or `/tmp`.
    temp_base: []const u8 = "",
};

/// The prepared spawn options of the Claude catalog refresh child.
pub const PreparedSpawn = struct {
    argv: []const []const u8,
    env: std.process.Environ.Map,
    cwd: []const u8,
    profile: Profile,
    /// True when an OS sandbox wraps `argv`; false on passthrough or unavailable backends.
    sandboxed: bool,
};

/// macOS: the user's login keychain file below `home`. Claude Code opens it in its own process
/// to read its login item; `securityd` still enforces item ACLs. Ymir never reads it.
const LOGIN_KEYCHAIN: ?[]const u8 = if (builtin.os.tag == .macos)
    "Library/Keychains/login.keychain-db"
else
    null;

/// Builds the sandbox profile for the Claude catalog refresh child (never wider than the session
/// child in `backend/child.zig:agent_backend_profile`):
/// - Reads: open with hides (`read_roots = null`), matching `agent_backend_profile`, so every
///   install layout (asdf/mise/volta/nvm/Nix shims and wrappers) starts as in a session.
/// - Writes: only `temp_dir` (private 0700 `TMPDIR`/`CLAUDE_CODE_TMPDIR`/`cwd`),
///   `$XDG_CACHE_HOME/claude` when set and absolute, and Claude's own trees
///   (`products.CLAUDE_CODE.sandbox_trees`, including `.claude.json.*` atomic siblings) so an
///   OAuth refresh during the fetch cannot lose a rotated token. On macOS, the login keychain
///   file stays read-only (as in the session; `securityd` handles item updates via IPC).
/// - Hidden: `project` (with git top and main checkout), `ymir_home`, and policy floor
///   `@ymir_state`/`@secrets` paths under `home` and `account_home`.
/// - Sockets: `SSH_AUTH_SOCK` and `ymir-mcp-*` prefix denied; no MCP socket allowed.
/// - Network: open (`.on`), because `initialize` fetches the account's live `/model` list and
///   may refresh Claude's OAuth token against Anthropic endpoints.
pub fn build_profile(
    arena: Allocator,
    io: std.Io,
    exe_path: []const u8,
    temp_dir: []const u8,
    xdg_cache_home: []const u8,
    ssh_agent: []const u8,
    context: SandboxContext,
) ProfileError!Profile {
    assert(exe_path.len > 0);
    assert(temp_dir.len > 0);

    const temp_real = try resolve_path(arena, io, temp_dir);
    var write_roots: std.ArrayList([]const u8) = .empty;
    try append_unique_path(arena, &write_roots, temp_real);

    if (xdg_cache_home.len > 0 and std.fs.path.isAbsolute(xdg_cache_home)) {
        const xdg_cache = try std.fs.path.join(arena, &.{ xdg_cache_home, "claude" });
        try append_unique_path(arena, &write_roots, try resolve_path(arena, io, xdg_cache));
    }

    const hides = try build_hides(arena, io, context);

    var sockets: []const []const u8 = &.{};
    if (std.fs.path.isAbsolute(ssh_agent)) {
        const socket = paths.real_path(arena, io, ssh_agent) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => ssh_agent,
        };
        sockets = try arena.dupe([]const u8, &.{socket});
    }

    var profile: Profile = .{
        .write_roots = write_roots.items,
        .write_named = write_roots.items,
        .hide = hides,
        .sockets_deny = sockets,
        .socket_prefixes_deny = &.{McpServer.SOCKET_FOLDER_PREFIX},
        .read_roots = null,
        .net = .{ .mode = .on },
        .writes_open = false,
    };
    try set_claude_own_trees(arena, io, &profile, context.home);
    profile.reveal = try build_reveals(
        arena,
        io,
        exe_path,
        write_roots.items,
        profile.own,
        context.home,
    );
    try profile.check_depth();
    assert(profile.reveal.len >= 1);
    return profile;
}

fn set_claude_own_trees(
    arena: Allocator,
    io: std.Io,
    profile: *Profile,
    home: []const u8,
) Allocator.Error!void {
    var own_resolved: std.ArrayList([]const u8) = .empty;
    var own_names: std.ArrayList([]const u8) = .empty;
    for (products.CLAUDE_CODE.sandbox_trees) |raw_tree| {
        const expanded = try descriptor.expand_home_path(arena, raw_tree, home) orelse continue;
        if (expanded.len == 0) continue;
        const resolved = try resolve_path(arena, io, expanded);
        try own_resolved.append(arena, resolved);
        try own_names.append(arena, expanded);
    }
    profile.set_own(own_resolved.items, own_names.items);
}

fn build_hides(
    arena: Allocator,
    io: std.Io,
    context: SandboxContext,
) Allocator.Error![]const Profile.Hide {
    var candidates: std.ArrayList([]const u8) = .empty;
    if (context.project.len > 0) {
        const project = try resolve_path(arena, io, context.project);
        const top = try Profile.git_top(arena, io, project);
        try candidates.append(arena, project);
        try candidates.append(arena, top.root);
        const common_is_git = std.mem.eql(u8, std.fs.path.basename(top.common), ".git");
        if (top.common.len > 0 and common_is_git) {
            if (std.fs.path.dirname(top.common)) |main| try candidates.append(arena, main);
        }
    }
    if (context.ymir_home.len > 0) {
        try candidates.append(arena, try resolve_path(arena, io, context.ymir_home));
    }
    // Claude reads and writes its own login under `<home>/.claude` (own tree); omit
    // `<home>/.claude` subpaths from `hide` so bwrap does not mount `/dev/null` over them.
    const home_claude = if (context.home.len > 0)
        try resolve_path(arena, io, try std.fs.path.join(arena, &.{ context.home, ".claude" }))
    else
        "";
    const floor = try floor_paths(arena, .{
        .home = context.home,
        .account_home = context.account_home,
        .state = context.ymir_home,
        .project = context.project,
    });
    for (floor) |entry| {
        if (entry.set != .ymir_state and entry.set != .secrets) continue;
        const tree = Profile.glob_tree(entry.glob, false) orelse continue;
        const resolved = try resolve_path(arena, io, tree);
        if (home_claude.len > 0 and Profile.in_tree(resolved, home_claude)) continue;
        try candidates.append(arena, resolved);
    }

    var hides: std.ArrayList(Profile.Hide) = .empty;
    for (candidates.items) |path| {
        if (std.mem.eql(u8, path, "/")) continue;
        if (hidden_by(hides.items, path)) continue;
        try hides.append(arena, .{ .path = path, .tree = true });
    }
    assert(hides.items.len <= Profile.LIST_MAX);
    return hides.items;
}

fn build_reveals(
    arena: Allocator,
    io: std.Io,
    exe_path: []const u8,
    write_roots: []const []const u8,
    own_trees: []const []const u8,
    home: []const u8,
) Allocator.Error![]const Profile.Reveal {
    var reveal: std.ArrayList(Profile.Reveal) = .empty;
    for (write_roots) |root| {
        try append_unique_reveal(arena, &reveal, .{ .path = root, .write = true });
    }
    // Own trees open again after `hide`: a hidden project can hold `home`.
    for (own_trees) |tree| {
        try append_unique_reveal(arena, &reveal, .{ .path = tree, .write = true });
    }
    // Reveal both the symlink path (parent symlinks resolved, leaf kept) and the real target so
    // symlinked binaries even inside a hidden project execute cleanly under Seatbelt and bwrap.
    const exe_link = try resolve_parent_keep_leaf(arena, io, exe_path);
    try append_unique_reveal(arena, &reveal, .{ .path = exe_link, .write = false });
    if (paths.real_path(arena, io, exe_path)) |exe_real| {
        try append_unique_reveal(arena, &reveal, .{ .path = exe_real, .write = false });
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    if (LOGIN_KEYCHAIN) |rel| {
        if (std.fs.path.isAbsolute(home)) {
            const keychain = try std.fs.path.join(arena, &.{ home, rel });
            const resolved = try resolve_path(arena, io, keychain);
            try append_unique_reveal(arena, &reveal, .{ .path = resolved, .write = false });
        }
    }
    return reveal.items;
}

/// Prepares the sandboxed spawn argv, environment, working directory and profile for the refresh
/// child. Uses `guard.prepare` with `.accepted = .full`: macOS (Seatbelt) and Linux (bwrap) wrap
/// `argv` with the profile, while a platform without a sandbox (Windows `.passthrough`, or an
/// unavailable backend) keeps today's unwrapped `argv` behavior.
pub fn prepare_spawn(
    arena: Allocator,
    io: std.Io,
    guard: *const Guard,
    exe_path: []const u8,
    env: *const std.process.Environ.Map,
    temp_dir: []const u8,
    context: SandboxContext,
) PrepareError!PreparedSpawn {
    assert(exe_path.len > 0);
    assert(temp_dir.len > 0);
    const temp_real = try resolve_path(arena, io, temp_dir);
    const xdg_cache_home = env.get("XDG_CACHE_HOME") orelse "";
    const ssh_agent = env.get("SSH_AUTH_SOCK") orelse "";
    const profile = try build_profile(
        arena,
        io,
        exe_path,
        temp_real,
        xdg_cache_home,
        ssh_agent,
        context,
    );

    const raw_argv = try arena.alloc([]const u8, ARGS.len + 1);
    raw_argv[0] = exe_path;
    @memcpy(raw_argv[1..], &ARGS);

    var env_list: std.ArrayList([]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "TMPDIR")) continue;
        if (std.mem.eql(u8, key, "CLAUDE_CODE_TMPDIR")) continue;
        if (std.mem.eql(u8, key, "SSH_AUTH_SOCK")) continue;
        try env_list.append(arena, try arena.print("{s}={s}", .{ key, entry.value_ptr.* }));
    }
    try env_list.append(arena, try arena.print("TMPDIR={s}", .{temp_real}));
    try env_list.append(arena, try arena.print("CLAUDE_CODE_TMPDIR={s}", .{temp_real}));

    // Platforms without an OS sandbox (Windows `.passthrough`, or an unavailable backend) accept
    // the missing sandbox capabilities so the refresh keeps today's unwrapped argv behavior.
    var missing: guard_module.Capabilities = .empty;
    const prepared_opts = try guard_module.prepare(
        arena,
        guard,
        .{
            .profile = &profile,
            .options = .{
                .argv = raw_argv,
                .env = env_list.items,
                .cwd = temp_real,
            },
            .accepted = .full,
        },
        &missing,
    );

    var child_env: std.process.Environ.Map = .init(arena);
    for (prepared_opts.env) |entry| {
        const key, const value = std.mem.cutScalar(u8, entry, '=') orelse continue;
        if (std.process.Environ.Map.validateKeyForPut(key)) {
            try child_env.put(key, value);
        }
    }
    const sandboxed = guard.available and guard.kind != .passthrough and missing.count() == 0;
    return .{
        .argv = prepared_opts.argv,
        .env = child_env,
        .cwd = temp_real,
        .profile = profile,
        .sandboxed = sandboxed,
    };
}

fn hidden_by(hides: []const Profile.Hide, path: []const u8) bool {
    for (hides) |item| {
        if (Profile.in_tree(path, item.path)) return true;
    }
    return false;
}

fn append_unique_path(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    path: []const u8,
) Allocator.Error!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    try list.append(arena, path);
}

fn append_unique_reveal(
    arena: Allocator,
    list: *std.ArrayList(Profile.Reveal),
    item: Profile.Reveal,
) Allocator.Error!void {
    for (list.items) |existing| {
        if (existing.write == item.write and std.mem.eql(u8, existing.path, item.path)) return;
    }
    try list.append(arena, item);
}

fn trim_trailing_slashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    return path[0..end];
}

/// Resolves `path` to its canonical real path; if the leaf does not exist yet, resolves the
/// deepest existing ancestor (bounded by `Profile.ANCESTORS_MAX`) and appends the suffix.
fn resolve_path(
    arena: Allocator,
    io: std.Io,
    path: []const u8,
) Allocator.Error![]const u8 {
    if (paths.real_path(arena, io, path)) |real| {
        return real;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var cur = trim_trailing_slashes(path);
    var suffix_parts: std.ArrayList([]const u8) = .empty;
    for (0..Profile.ANCESTORS_MAX) |_| {
        if (cur.len <= 1) break;
        const base = std.fs.path.basename(cur);
        const parent = std.fs.path.dirname(cur) orelse break;
        try suffix_parts.append(arena, base);
        cur = trim_trailing_slashes(parent);
        if (paths.real_path(arena, io, cur)) |real_parent| {
            var parts: std.ArrayList([]const u8) = .empty;
            try parts.append(arena, real_parent);
            var idx = suffix_parts.items.len;
            while (idx > 0) {
                idx -= 1;
                try parts.append(arena, suffix_parts.items[idx]);
            }
            return std.fs.path.join(arena, parts.items);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return arena.dupe(u8, path);
}

/// Resolves symlinks in `path`'s parent folders while preserving the leaf name.
fn resolve_parent_keep_leaf(
    arena: Allocator,
    io: std.Io,
    path: []const u8,
) Allocator.Error![]const u8 {
    const trimmed = trim_trailing_slashes(path);
    const parent = std.fs.path.dirname(trimmed) orelse return arena.dupe(u8, trimmed);
    const base = std.fs.path.basename(trimmed);
    const real_parent = try resolve_path(arena, io, parent);
    return std.fs.path.join(arena, &.{ real_parent, base });
}

fn temp_base_of(
    env: *const std.process.Environ.Map,
    context: SandboxContext,
) error{SpawnFailed}![]const u8 {
    if (context.temp_base.len > 0) return context.temp_base;
    if (env.get("TMPDIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    if (builtin.os.tag == .windows) {
        if (env.get("TEMP")) |dir| {
            if (dir.len > 0) return dir;
        }
        if (env.get("TMP")) |dir| {
            if (dir.len > 0) return dir;
        }
        return error.SpawnFailed;
    }
    return "/tmp";
}

fn create_temp_dir(
    arena: Allocator,
    io: std.Io,
    base_dir: []const u8,
) error{ OutOfMemory, SpawnFailed }![]const u8 {
    assert(base_dir.len > 0);
    std.Io.Dir.cwd().createDirPath(io, base_dir) catch return error.SpawnFailed;
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const hex = std.fmt.bytesToHex(random_bytes, .lower);
    const name = try arena.print("{s}{s}", .{ TEMP_PREFIX, hex });
    const dir = try std.fs.path.join(arena, &.{ base_dir, name });
    const perms: std.Io.Dir.Permissions = if (builtin.os.tag == .windows)
        .default_dir
    else
        .fromMode(0o700);
    std.Io.Dir.cwd().createDir(io, dir, perms) catch return error.SpawnFailed;
    return dir;
}

fn sweep_stale_temp_dirs(io: std.Io, base_dir: []const u8, now: std.Io.Timestamp) void {
    if (base_dir.len == 0) return;
    var folder = std.Io.Dir.cwd().openDir(io, base_dir, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch return;
    defer folder.close(io);
    const cutoff = now.nanoseconds - STALE_TEMP_AGE_NS;
    var entries = folder.iterate();
    for (0..SWEEP_SCAN_MAX) |_| {
        const entry = (entries.next(io) catch break) orelse break;
        if (!std.mem.startsWith(u8, entry.name, TEMP_PREFIX)) continue;
        const stat = folder.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        if (stat.kind != .directory) continue;
        if (stat.mtime.nanoseconds > cutoff) continue;
        folder.deleteTree(io, entry.name) catch |err| {
            std.log.debug("claude catalog: stale temp sweep failed: {t}", .{err});
        };
    }
}

fn delete_temp_dir(io: std.Io, dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, dir) catch |err| {
        std.log.debug("claude catalog: temp folder cleanup failed: {t}", .{err});
    };
}

/// `model` (`claude-code/<id>`) can be sent: the route is Claude Code and the id passes the
/// syntax check. The list never gates use (lesson 193): an unlisted id is sent and Claude
/// decides.
pub fn usable(model: []const u8) bool {
    const prefix = ROUTE ++ "/";
    if (!std.mem.startsWith(u8, model, prefix)) return false;
    return model_catalog.id_valid(model[prefix.len..]);
}

/// Runs `exe_path` once inside the OS sandbox, sends the `initialize` request, and returns the
/// parsed models of the reply. The child is ended when the reply is read, at the timeout, or at
/// the byte limit, and its private temp folder is deleted after exit.
pub fn fetch(
    arena: Allocator,
    io: std.Io,
    guard: *const Guard,
    exe_path: []const u8,
    env: *const std.process.Environ.Map,
    context: SandboxContext,
    timeout_ms: u32,
) FetchError!model_catalog.Parsed {
    assert(exe_path.len > 0);
    assert(timeout_ms > 0);
    const base_dir = try temp_base_of(env, context);
    sweep_stale_temp_dirs(io, base_dir, std.Io.Clock.real.now(io));
    const temp_dir = try create_temp_dir(arena, io, base_dir);
    defer delete_temp_dir(io, temp_dir);

    const prepared = prepare_spawn(
        arena,
        io,
        guard,
        exe_path,
        env,
        temp_dir,
        context,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathTooDeep, error.PathUnresolved, error.CapabilityMissing => {
            return error.SpawnFailed;
        },
    };
    if (!prepared.sandboxed) {
        const why = if (!guard.available and guard.why.len > 0) guard.why else guard.kind.name();
        std.log.info("claude catalog: running refresh child unwrapped ({s})", .{why});
    }
    var child = std.process.spawn(io, .{
        .argv = prepared.argv,
        .environ_map = &prepared.env,
        .cwd = .{ .path = prepared.cwd },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return error.SpawnFailed;
    defer child.kill(io);

    const stdin = child.stdin.?;
    stdin.writeStreamingAll(io, INITIALIZE_LINE) catch return error.BadOutput;
    stdin.close(io);
    child.stdin = null;

    var streams_buffer: std.Io.File.MultiReader.Buffer(1) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(arena, io, streams_buffer.toStreams(), &.{child.stdout.?});
    defer multi_reader.deinit();
    const reader = multi_reader.reader(0);
    const duration: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(timeout_ms),
        .clock = .awake,
    } };
    const deadline = duration.toDeadline(io);
    // Each step reads at least one byte, so the byte limit bounds the loop.
    var scanned: usize = 0;
    for (0..model_catalog.BODY_BYTES_MAX) |_| {
        const bytes = reader.buffered();
        while (std.mem.findScalarPos(u8, bytes, scanned, '\n')) |end| {
            const line = std.mem.trim(u8, bytes[scanned..end], " \t\r");
            scanned = end + 1;
            if (line.len == 0) continue;
            if (try model_catalog.parse_claude_line(arena, line, REQUEST_ID)) |found| {
                return found;
            }
        }
        if (bytes.len > model_catalog.BODY_BYTES_MAX) return error.BadOutput;
        multi_reader.fill(READ_STEP_BYTES, deadline) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => return error.BadOutput,
        };
    }
    return error.BadOutput;
}

/// The failure of a fetch error.
pub fn failure_of(err: FetchError) model_catalog.Failure {
    return switch (err) {
        error.OutOfMemory, error.BadOutput => .bad_output,
        error.SpawnFailed => .missing_cli,
        error.Timeout => .timeout,
        error.NotLoggedIn => .not_logged_in,
    };
}

/// What one refresh did.
pub const Outcome = enum {
    /// The list was not due.
    fresh,
    /// A new list was written.
    refreshed,
    /// The source gave no list; the last list stays, with the failure.
    failed,
    /// Another runner refreshes this route.
    locked,
};

/// The CLI side of a refresh: the found executable and its version, or why there is none.
pub const Cli = union(enum) {
    ready: struct {
        exe_path: []const u8,
        version: []const u8,
        env: *const std.process.Environ.Map,
        sandbox: SandboxContext = .{},
    },
    unavailable: model_catalog.Failure,
};

pub const RefreshMode = enum { due, now };

pub const RefreshOptions = struct {
    dir: []const u8,
    key_tag: model_catalog.KeyTag,
    /// Wall time for the list's age.
    now_ms: i64,
    /// Real wall time for the lock's age (file times are real).
    lock_now_ms: i64,
    mode: RefreshMode,
    interval_ms: i64 = model_catalog.REFRESH_INTERVAL_MS,
    timeout_ms: u32 = TIMEOUT_MS,
};

/// Opus versions that Claude Code runs by full id but may leave out of its `initialize` list: its
/// `opus` alias names one version, which depends on the CLI version.
const PINNED = [_]model_catalog.Entry{
    .{
        .id = "claude-opus-5-6",
        .name = "Opus 5.6",
        .window = 1_000_000,
        .efforts = PINNED_EFFORTS,
    },
    .{
        .id = "claude-opus-5-5",
        .name = "Opus 5.5",
        .window = 1_000_000,
        .efforts = PINNED_EFFORTS,
    },
};
const PINNED_EFFORTS: model_catalog.Efforts = .initMany(&.{ .low, .medium, .high, .xhigh, .max });

/// `entries`, then each pinned version that no visible entry names or resolves to.
fn with_pinned(
    arena: Allocator,
    entries: []const model_catalog.Entry,
) Allocator.Error![]const model_catalog.Entry {
    var out: std.ArrayList(model_catalog.Entry) = .empty;
    try out.ensureTotalCapacityPrecise(arena, entries.len + PINNED.len);
    out.appendSliceAssumeCapacity(entries);
    for (PINNED) |pin| {
        const shown = for (entries) |entry| {
            if (std.mem.eql(u8, entry.id, pin.id)) break true;
            if (!entry.hidden and std.mem.startsWith(u8, entry.resolved, pin.id)) break true;
        } else false;
        if (!shown and out.items.len < model_catalog.LISTED_MAX) out.appendAssumeCapacity(pin);
    }
    return out.items;
}
/// Refreshes the cache file of Claude Code when it is due (or now), under the route's lock. A
/// failure keeps the last good rows and records why.
pub fn refresh(
    arena: Allocator,
    io: std.Io,
    guard: *const Guard,
    cli: Cli,
    options: RefreshOptions,
) error{OutOfMemory}!Outcome {
    assert(options.dir.len > 0);
    const version = switch (cli) {
        .ready => |ready| ready.version,
        .unavailable => "",
    };
    const prior = try model_catalog.read(arena, io, options.dir, ROUTE);
    const prior_list: ?*const model_catalog.List = if (prior) |*found| &found.list else null;
    switch (options.mode) {
        .now => {},
        .due => {
            const due = model_catalog.refresh_due(
                prior_list,
                options.now_ms,
                options.key_tag,
                version,
                options.interval_ms,
            );
            if (due == null) return .fresh;
        },
    }
    model_catalog.make_dir(io, options.dir) catch |err| {
        std.log.warn("model catalog: {s} folder not made: {t}", .{ ROUTE, err });
        return .failed;
    };
    if (!model_catalog.lock(io, options.dir, ROUTE, options.lock_now_ms)) return .locked;
    defer model_catalog.unlock(io, options.dir, ROUTE);

    var list: model_catalog.List = if (prior_list) |found| found.* else .{
        .route = ROUTE,
        .source = .claude_initialize,
        .origin = .cached,
        .fetched_ms = 0,
        .key_tag = options.key_tag,
        .entries = &.{},
    };
    const failure: model_catalog.Failure = switch (cli) {
        .unavailable => |why| why,
        .ready => |ready| if (fetch(
            arena,
            io,
            guard,
            ready.exe_path,
            ready.env,
            ready.sandbox,
            options.timeout_ms,
        )) |parsed| {
            if (parsed.efforts_dropped > 0) {
                std.log.info("model catalog: claude-code named {d} unknown effort levels", .{
                    parsed.efforts_dropped,
                });
            }
            list = .{
                .route = ROUTE,
                .source = .claude_initialize,
                .origin = .live,
                .fetched_ms = options.now_ms,
                .version = ready.version,
                .key_tag = options.key_tag,
                .entries = try with_pinned(arena, parsed.entries),
            };
            try write_logged(io, arena, options.dir, &list);
            return .refreshed;
        } else |err| failure_of(err),
    };
    list.failure = failure;
    list.failed_ms = options.now_ms;
    try write_logged(io, arena, options.dir, &list);
    return .failed;
}

fn write_logged(
    io: std.Io,
    scratch: Allocator,
    dir: []const u8,
    list: *const model_catalog.List,
) error{OutOfMemory}!void {
    model_catalog.write(io, scratch, dir, list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NameTooLong, error.WriteFailed => {
            std.log.warn("model catalog: {s} list not written: {t}", .{ ROUTE, err });
        },
    };
}

const testing = std.testing;

test "claude catalog: usable takes any valid claude-code id" {
    try testing.expect(usable("claude-code/fable"));
    try testing.expect(usable("claude-code/claude-nova-9"));
    try testing.expect(!usable("claude-code/"));
    try testing.expect(!usable("claude-code/a b"));
    try testing.expect(!usable("antigravity/fable"));
}

const ListProbe = struct {
    entries: []const []const u8,

    fn probe(self: *ListProbe) bwrap.Probe {
        return .{ .context = self, .kind_fn = kind_of };
    }

    fn kind_of(context: *anyopaque, path: []const u8) bwrap.Probe.Kind {
        const self: *ListProbe = @ptrCast(@alignCast(context));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry, path)) return .file;
            if (entry.len == path.len + 1 and std.mem.startsWith(u8, entry, path) and
                entry[path.len] == '/')
            {
                return .folder;
            }
        }
        return .missing;
    }
};

fn has_bwrap_pair(argv: []const []const u8, flag: []const u8, path: []const u8) bool {
    var i: usize = 0;
    while (i + 2 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], flag) and
            std.mem.eql(u8, argv[i + 1], path) and
            std.mem.eql(u8, argv[i + 2], path))
        {
            return true;
        }
    }
    return false;
}

fn has_bwrap_arg2(argv: []const []const u8, flag: []const u8, value: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], flag) and std.mem.eql(u8, argv[i + 1], value)) {
            return true;
        }
    }
    return false;
}

fn has_arg(argv: []const []const u8, want: []const u8) bool {
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, want)) return true;
    }
    return false;
}

test "claude catalog: seatbelt wraps spawn argv and confines reads, writes and sockets" {
    if (builtin.os.tag == .windows) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const project = try std.fs.path.join(arena, &.{ root, "project" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const temp = try std.fs.path.join(arena, &.{ root, "refresh-tmp" });
    const bin_dir = try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    const claude_dir = try std.fs.path.join(arena, &.{ home, ".claude" });
    const cache_dir = try std.fs.path.join(arena, &.{ home, ".cache", "claude" });
    const ssh_dir = try std.fs.path.join(arena, &.{ home, ".ssh" });
    for ([_][]const u8{
        home, project, state, temp, bin_dir, claude_dir, cache_dir, ssh_dir,
    }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const exe = try std.fs.path.join(arena, &.{ bin_dir, "claude" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = exe, .data = "#!/bin/sh\n" });
    const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_json, .data = "{}" });
    const agent_sock = try std.fs.path.join(arena, &.{ root, "agent.sock" });

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("SSH_AUTH_SOCK", agent_sock);
    try env.put("CLAUDE_CODE_OAUTH_TOKEN", "test-token");

    const guard: Guard = .{ .kind = .seatbelt, .available = true };
    const prepared = try prepare_spawn(arena, io, &guard, exe, &env, temp, .{
        .home = home,
        .project = project,
        .ymir_home = state,
    });

    try testing.expect(prepared.argv.len >= 3 + 1 + ARGS.len);
    try testing.expectEqualStrings(seatbelt.SANDBOX_EXEC, prepared.argv[0]);
    try testing.expectEqualStrings("-p", prepared.argv[1]);
    const sbpl = prepared.argv[2];
    try testing.expect(prepared.sandboxed);
    try testing.expect(std.mem.find(u8, sbpl, "(deny file-write*)") != null);
    try testing.expect(std.mem.find(u8, sbpl, "(deny file-read*)") == null);
    try testing.expect(
        std.mem.find(u8, sbpl, "(deny network-outbound (remote ip \"*:*\"))") == null,
    );
    const write_temp = try arena.print("(allow file-read* file-write* (subpath \"{s}\"))", .{temp});
    const write_cache = try arena.print(
        "(allow file-read* file-write* (subpath \"{s}\")",
        .{cache_dir},
    );
    const write_claude = try arena.print(
        "(allow file-read* file-write* (subpath \"{s}\")",
        .{claude_dir},
    );
    const write_json = try arena.print(
        "(allow file-read* file-write* (subpath \"{s}\")",
        .{claude_json},
    );
    const read_exe = try arena.print("(allow file-read* (subpath \"{s}\"))", .{exe});
    const deny_agent = try arena.print(
        "(deny network-outbound (literal \"{s}\"))",
        .{agent_sock},
    );
    try testing.expect(std.mem.find(u8, sbpl, write_temp) != null);
    try testing.expect(std.mem.find(u8, sbpl, write_cache) != null);
    try testing.expect(std.mem.find(u8, sbpl, write_claude) != null);
    try testing.expect(std.mem.find(u8, sbpl, write_json) != null);
    try testing.expect(std.mem.find(u8, sbpl, read_exe) != null);
    try testing.expect(std.mem.find(u8, sbpl, deny_agent) != null);
    try testing.expect(std.mem.find(u8, sbpl, McpServer.SOCKET_FOLDER_PREFIX) != null);

    // Profile permissions: open reads with hides; only temp and Claude own trees are writable.
    try testing.expect(!prepared.profile.writes_open);
    try testing.expectEqual(products.CLAUDE_CODE.sandbox_trees.len, prepared.profile.own.len);
    try testing.expectEqual(Profile.NetMode.on, prepared.profile.net.effective());
    try testing.expect(prepared.profile.read_roots == null);
    try testing.expect(prepared.profile.writable(temp));
    try testing.expect(prepared.profile.writable(cache_dir));
    try testing.expect(prepared.profile.writable(claude_dir));
    try testing.expect(prepared.profile.writable(claude_json));
    try testing.expect(!prepared.profile.writable(project));
    try testing.expect(!prepared.profile.writable(state));

    // Trailing argv is [exe] ++ ARGS.
    const tail = prepared.argv[prepared.argv.len - (1 + ARGS.len) ..];
    try testing.expectEqualStrings(exe, tail[0]);
    for (ARGS, 0..) |arg, i| try testing.expectEqualStrings(arg, tail[1 + i]);

    // Working directory and env: private temp dir as cwd/TMPDIR/CLAUDE_CODE_TMPDIR; SSH stripped.
    try testing.expectEqualStrings(temp, prepared.cwd);
    try testing.expectEqualStrings(temp, prepared.env.get("TMPDIR") orelse "");
    try testing.expectEqualStrings(temp, prepared.env.get("CLAUDE_CODE_TMPDIR") orelse "");
    try testing.expect(prepared.env.get("SSH_AUTH_SOCK") == null);
    try testing.expectEqualStrings(
        "test-token",
        prepared.env.get("CLAUDE_CODE_OAUTH_TOKEN") orelse "",
    );
}

test "claude catalog: bwrap wraps spawn argv with open reads, hides and own writable trees" {
    if (builtin.os.tag == .windows) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const project = try std.fs.path.join(arena, &.{ root, "project" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ project, ".git" }));
    const temp = try std.fs.path.join(arena, &.{ root, "refresh-tmp" });
    const exe = try std.fs.path.join(arena, &.{ home, ".local", "bin", "claude" });
    const claude_dir = try std.fs.path.join(arena, &.{ home, ".claude" });
    const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
    const cache_dir = try std.fs.path.join(arena, &.{ home, ".cache", "claude" });
    const ssh_dir = try std.fs.path.join(arena, &.{ home, ".ssh" });
    const agent_sock = try std.fs.path.join(arena, &.{ root, "agent.sock" });
    const mcp_parent = McpServer.SOCKET_FOLDER_PREFIX[0..std.mem.findScalarLast(
        u8,
        McpServer.SOCKET_FOLDER_PREFIX,
        '/',
    ).?];

    var probe_list: ListProbe = .{ .entries = &.{
        try arena.print("{s}/", .{mcp_parent}),
        try arena.print("{s}/", .{temp}),
        try arena.print("{s}/", .{cache_dir}),
        try arena.print("{s}/", .{claude_dir}),
        claude_json,
        exe,
        try arena.print("{s}/", .{project}),
        try arena.print("{s}/", .{ssh_dir}),
        agent_sock,
    } };
    var env: std.process.Environ.Map = .init(arena);
    try env.put("SSH_AUTH_SOCK", agent_sock);

    const guard: Guard = .{
        .kind = .bwrap,
        .available = true,
        .probe = probe_list.probe(),
    };
    const prepared = try prepare_spawn(arena, io, &guard, exe, &env, temp, .{
        .home = home,
        .project = project,
    });

    try testing.expect(prepared.sandboxed);
    try testing.expectEqualStrings(bwrap.BWRAP, prepared.argv[0]);
    try testing.expect(has_bwrap_pair(prepared.argv, "--ro-bind", "/"));
    try testing.expect(has_bwrap_pair(prepared.argv, "--bind", temp));
    try testing.expect(has_bwrap_pair(prepared.argv, "--bind", cache_dir));
    try testing.expect(has_bwrap_pair(prepared.argv, "--bind", claude_dir));
    try testing.expect(has_bwrap_pair(prepared.argv, "--bind", claude_json));
    try testing.expect(has_bwrap_pair(prepared.argv, "--ro-bind", exe));
    try testing.expect(has_bwrap_arg2(prepared.argv, "--tmpfs", project));
    try testing.expect(has_bwrap_arg2(prepared.argv, "--tmpfs", ssh_dir));
    try testing.expect(has_bwrap_arg2(prepared.argv, "--tmpfs", mcp_parent));
    try testing.expect(has_bwrap_arg2(prepared.argv, "--unsetenv", "SSH_AUTH_SOCK"));
    try testing.expect(!has_arg(prepared.argv, "--unshare-net"));
    try testing.expect(has_arg(prepared.argv, "--unshare-pid"));
    try testing.expect(has_arg(prepared.argv, "--die-with-parent"));
    try testing.expectEqualStrings(temp, prepared.env.get("TMPDIR") orelse "");
    try testing.expectEqualStrings(temp, prepared.env.get("CLAUDE_CODE_TMPDIR") orelse "");

    const tail = prepared.argv[prepared.argv.len - (1 + ARGS.len) ..];
    try testing.expectEqualStrings(exe, tail[0]);
    for (ARGS, 0..) |arg, i| try testing.expectEqualStrings(arg, tail[1 + i]);
}

test "claude catalog: passthrough and unavailable guard keep unwrapped argv" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const temp = try std.fs.path.join(arena, &.{ root, "refresh-tmp" });
    try std.Io.Dir.cwd().createDirPath(io, temp);
    const exe = try std.fs.path.join(arena, &.{ root, "claude" });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("SSH_AUTH_SOCK", "/tmp/agent.sock");

    for ([_]Guard{
        .{ .kind = .passthrough, .available = true },
        .{ .kind = .seatbelt, .available = false, .why = "nested" },
    }) |guard| {
        const prepared = try prepare_spawn(arena, io, &guard, exe, &env, temp, .{});
        try testing.expectEqual(1 + ARGS.len, prepared.argv.len);
        try testing.expectEqualStrings(exe, prepared.argv[0]);
        for (ARGS, 0..) |arg, i| try testing.expectEqualStrings(arg, prepared.argv[1 + i]);
        try testing.expect(!prepared.sandboxed);
        try testing.expectEqualStrings(temp, prepared.cwd);
        try testing.expectEqualStrings(temp, prepared.env.get("TMPDIR") orelse "");
        try testing.expectEqualStrings(temp, prepared.env.get("CLAUDE_CODE_TMPDIR") orelse "");
        try testing.expect(prepared.env.get("SSH_AUTH_SOCK") == null);
    }
}

test "claude catalog: profile rejects paths deeper than ancestor limit" {
    if (builtin.os.tag == .windows) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var deep: std.ArrayList(u8) = .empty;
    for (0..Profile.ANCESTORS_MAX + 2) |_| try deep.appendSlice(arena, "/a");
    var env: std.process.Environ.Map = .init(arena);
    const guard: Guard = .{ .kind = .seatbelt, .available = true };
    try testing.expectError(
        error.PathTooDeep,
        prepare_spawn(arena, testing.io, &guard, "/usr/bin/true", &env, deep.items, .{}),
    );
}

test "claude catalog: profile handles missing paths, xdg cache and separate account home" {
    if (builtin.os.tag == .windows) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "missing-home" });
    const account_home = try std.fs.path.join(arena, &.{ root, "account-home" });
    const xdg_cache = try std.fs.path.join(arena, &.{ root, "xdg-cache" });
    const temp = try std.fs.path.join(arena, &.{ root, "tmp" });
    try std.Io.Dir.cwd().createDirPath(io, temp);

    const profile = try build_profile(
        arena,
        io,
        "/usr/bin/true",
        temp,
        xdg_cache,
        "",
        .{ .home = home, .account_home = account_home },
    );
    const xdg_claude = try std.fs.path.join(arena, &.{ xdg_cache, "claude" });
    try testing.expect(profile.writable(temp));
    try testing.expect(profile.writable(xdg_claude));
    const acct_creds = try std.fs.path.join(
        arena,
        &.{ account_home, ".claude", ".credentials.json" },
    );
    const home_creds = try std.fs.path.join(arena, &.{ home, ".claude", ".credentials.json" });
    try testing.expect(hidden_by(profile.hide, acct_creds));
    try testing.expect(!hidden_by(profile.hide, home_creds));

    // Empty home still yields a valid profile covering temp and exe.
    const no_home = try build_profile(arena, io, "/usr/bin/true", temp, "", "", .{});
    try testing.expect(no_home.writable(temp));
    try testing.expectEqual(@as(usize, 1), no_home.write_roots.len);
}

test "claude catalog: seatbelt hides project and secrets while running symlinked exe" {
    if (builtin.os.tag != .macos) return;
    const io = testing.io;
    const guard = guard_module.detect(testing.allocator, io, .seatbelt);
    if (!guard.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const project = try std.fs.path.join(arena, &.{ root, "project" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    const bin_dir = try std.fs.path.join(arena, &.{ project, "bin" });
    const claude_dir = try std.fs.path.join(arena, &.{ home, ".claude" });
    const cache_dir = try std.fs.path.join(arena, &.{ home, ".cache", "claude" });
    const ssh_dir = try std.fs.path.join(arena, &.{ home, ".ssh" });
    for ([_][]const u8{
        home, project, state, temp_base, bin_dir, claude_dir, cache_dir, ssh_dir,
    }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const settings_file = try std.fs.path.join(arena, &.{ claude_dir, "settings.json" });
    const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
    const proj_secret = try std.fs.path.join(arena, &.{ project, "secret.txt" });
    const ssh_key = try std.fs.path.join(arena, &.{ ssh_dir, "id_test" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = settings_file, .data = "ok-cfg" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_json, .data = "ok-json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = proj_secret, .data = "proj-secret" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ssh_key, .data = "ssh-secret" });

    const script = try arena.print(
        "#!/bin/sh\n" ++
            "read _line\n" ++
            "status='ok'\n" ++
            "cat '{s}' >/dev/null 2>&1 || status=\"$status,no-read-cfg\"\n" ++
            "cat '{s}' >/dev/null 2>&1 || status=\"$status,no-read-json\"\n" ++
            "cat '{s}' >/dev/null 2>&1 && status=\"$status,read-proj\"\n" ++
            "(echo x > '{s}/pwn') 2>/dev/null && status=\"$status,wrote-proj\"\n" ++
            "cat '{s}' >/dev/null 2>&1 && status=\"$status,read-ssh\"\n" ++
            "(echo x > \"$TMPDIR/ok.txt\") 2>/dev/null || status=\"$status,no-write-tmp\"\n" ++
            "(echo x > '{s}/ok.txt') 2>/dev/null || status=\"$status,no-write-cache\"\n" ++
            "printf '{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\"," ++
            "\"request_id\":\"ymir_models\",\"response\":{{\"claude_code_version\":\"%s\"," ++
            "\"models\":[{{\"value\":\"fable\",\"displayName\":\"Fable\"}}]}}}}}}\\n'" ++
            " \"$status\"\n",
        .{
            settings_file, claude_json, proj_secret, project, ssh_key, cache_dir,
        },
    );
    const real_exe = try std.fs.path.join(arena, &.{ bin_dir, "claude-real" });
    const link_exe = try std.fs.path.join(arena, &.{ bin_dir, "claude" });
    var file = try std.Io.Dir.cwd().createFile(io, real_exe, .{
        .permissions = .fromMode(0o755),
    });
    defer file.close(io);
    try file.writeStreamingAll(io, script);
    try std.Io.Dir.cwd().symLink(io, real_exe, link_exe, .{});

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");

    const parsed = try fetch(arena, io, &guard, link_exe, &env, .{
        .home = home,
        .project = project,
        .ymir_home = state,
        .temp_base = temp_base,
    }, 10_000);
    try testing.expectEqualStrings("ok", parsed.version);
    try testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try testing.expectEqualStrings("fable", parsed.entries[0].id);
}

test "claude catalog: seatbelt child creates CLAUDE_CODE_TMPDIR/claude-<uid>" {
    if (builtin.os.tag != .macos) return;
    const io = testing.io;
    const guard = guard_module.detect(testing.allocator, io, .seatbelt);
    if (!guard.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    const bin_dir = try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    for ([_][]const u8{ home, temp_base, bin_dir }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }

    const exe = try std.fs.path.join(arena, &.{ bin_dir, "claude" });
    const script =
        "#!/bin/sh\n" ++
        "read _line\n" ++
        "dir=\"${CLAUDE_CODE_TMPDIR:-/tmp}/claude-$(id -u)\"\n" ++
        "mkdir -p \"$dir\" || exit 1\n" ++
        "mkdir \"$dir/probe-$$\" || exit 1\n" ++
        "printf '{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"ymir_models\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"models\":[{\"value\":\"fable\",\"displayName\":\"Fable\"}]}}}\\n'\n";
    var file = try std.Io.Dir.cwd().createFile(io, exe, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");

    const parsed = try fetch(arena, io, &guard, exe, &env, .{
        .home = home,
        .temp_base = temp_base,
    }, 10_000);
    try testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try testing.expectEqualStrings("fable", parsed.entries[0].id);
}

test "claude catalog: seatbelt runs a shim that execs a binary outside SYSTEM_READS" {
    if (builtin.os.tag != .macos) return;
    const io = testing.io;
    const guard = guard_module.detect(testing.allocator, io, .seatbelt);
    if (!guard.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    const shims_dir = try std.fs.path.join(arena, &.{ root, "vm", "shims" });
    const install_bin = try std.fs.path.join(arena, &.{ root, "vm", "installs", "claude", "bin" });
    for ([_][]const u8{ home, temp_base, shims_dir, install_bin }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }

    const target_exe = try std.fs.path.join(arena, &.{ install_bin, "claude" });
    const target_script =
        "#!/bin/sh\n" ++
        "read _line\n" ++
        "printf '{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"ymir_models\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"models\":[{\"value\":\"shim-ok\",\"displayName\":\"Shim Ok\"}]}}}\\n'\n";
    {
        var f = try std.Io.Dir.cwd().createFile(io, target_exe, .{
            .permissions = .fromMode(0o755),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, target_script);
    }

    const shim_exe = try std.fs.path.join(arena, &.{ shims_dir, "claude" });
    const shim_script =
        "#!/bin/sh\n" ++
        "exec \"$(dirname \"$0\")/../installs/claude/bin/claude\" \"$@\"\n";
    {
        var f = try std.Io.Dir.cwd().createFile(io, shim_exe, .{
            .permissions = .fromMode(0o755),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, shim_script);
    }

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");

    const parsed = try fetch(arena, io, &guard, shim_exe, &env, .{
        .home = home,
        .temp_base = temp_base,
    }, 10_000);
    try testing.expectEqual(@as(usize, 1), parsed.entries.len);
    try testing.expectEqualStrings("shim-ok", parsed.entries[0].id);
}

test "claude catalog: seatbelt allows Claude own-tree writes while keeping keychain read-only" {
    if (builtin.os.tag != .macos) return;
    const io = testing.io;
    const guard = guard_module.detect(testing.allocator, io, .seatbelt);
    if (!guard.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const project = try std.fs.path.join(arena, &.{ root, "project" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    const claude_dir = try std.fs.path.join(arena, &.{ home, ".claude" });
    const share_dir = try std.fs.path.join(arena, &.{ home, ".local", "share", "claude" });
    const state_dir = try std.fs.path.join(arena, &.{ home, ".local", "state", "claude" });
    const cache_dir = try std.fs.path.join(arena, &.{ home, ".cache", "claude" });
    const keychain_dir = try std.fs.path.join(arena, &.{ home, "Library", "Keychains" });
    const bin_dir = try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    for ([_][]const u8{
        home,    project, temp_base, claude_dir, share_dir, state_dir, cache_dir, keychain_dir,
        bin_dir,
    }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
    const keychain_file = try std.fs.path.join(arena, &.{ keychain_dir, "login.keychain-db" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_json, .data = "{}" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = keychain_file, .data = "kc" });

    const script = try arena.print(
        "#!/bin/sh\n" ++
            "read _line\n" ++
            "status='ok'\n" ++
            "(echo tok > '{s}/token.json') 2>/dev/null || status=\"$status,no-write-claude\"\n" ++
            "(echo '{{}}' > '{s}.tmp.$$' && mv '{s}.tmp.$$' '{s}') 2>/dev/null" ++
            " || status=\"$status,no-write-json\"\n" ++
            "(echo x > '{s}/ok') 2>/dev/null || status=\"$status,no-write-share\"\n" ++
            "(echo x > '{s}/ok') 2>/dev/null || status=\"$status,no-write-state\"\n" ++
            "(echo x > '{s}/ok') 2>/dev/null || status=\"$status,no-write-cache\"\n" ++
            "cat '{s}' >/dev/null 2>&1 || status=\"$status,no-read-kc\"\n" ++
            "(echo x > '{s}') 2>/dev/null && status=\"$status,wrote-kc\"\n" ++
            "printf '{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\"," ++
            "\"request_id\":\"ymir_models\",\"response\":{{\"claude_code_version\":\"%s\"," ++
            "\"models\":[{{\"value\":\"fable\",\"displayName\":\"Fable\"}}]}}}}}}\\n'" ++
            " \"$status\"\n",
        .{
            claude_dir, claude_json, claude_json,   claude_json,   share_dir,
            state_dir,  cache_dir,   keychain_file, keychain_file,
        },
    );
    const exe = try std.fs.path.join(arena, &.{ bin_dir, "claude" });
    var file = try std.Io.Dir.cwd().createFile(io, exe, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");

    const parsed = try fetch(arena, io, &guard, exe, &env, .{
        .home = home,
        .project = project,
        .temp_base = temp_base,
    }, 10_000);
    try testing.expectEqualStrings("ok", parsed.version);
}

test "claude catalog: tokenSource none fails refresh and preserves prior list" {
    if (builtin.os.tag == .windows) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cat_dir = try std.fs.path.join(arena, &.{ root, "catalog" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    try std.Io.Dir.cwd().createDirPath(io, cat_dir);
    try std.Io.Dir.cwd().createDirPath(io, temp_base);

    const prior_entries = [_]model_catalog.Entry{.{
        .id = "prior-model",
        .name = "Prior Model",
        .window = 200_000,
    }};
    const prior_list: model_catalog.List = .{
        .route = ROUTE,
        .source = .claude_initialize,
        .origin = .live,
        .fetched_ms = 1_000,
        .version = "2.1.336",
        .key_tag = model_catalog.key_tag_of(""),
        .entries = &prior_entries,
    };
    try model_catalog.write(io, arena, cat_dir, &prior_list);

    const exe = try std.fs.path.join(arena, &.{ root, "fake-claude" });
    const script =
        "#!/bin/sh\n" ++
        "read _line\n" ++
        "printf '{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"ymir_models\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"none\"}," ++
        "\"models\":[{\"value\":\"default-only\",\"displayName\":\"Default\"}]}}}\\n'\n";
    var file = try std.Io.Dir.cwd().createFile(io, exe, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    const guard: Guard = .{ .kind = .passthrough, .available = true };
    const outcome = try refresh(arena, io, &guard, .{ .ready = .{
        .exe_path = exe,
        .version = "2.1.336",
        .env = &env,
        .sandbox = .{ .temp_base = temp_base },
    } }, .{
        .dir = cat_dir,
        .key_tag = model_catalog.key_tag_of(""),
        .now_ms = 2_000,
        .lock_now_ms = 2_000,
        .mode = .now,
        .timeout_ms = 10_000,
    });
    try testing.expectEqual(Outcome.failed, outcome);

    const stored = (try model_catalog.read(arena, io, cat_dir, ROUTE)) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?model_catalog.Failure, .not_logged_in), stored.list.failure);
    try testing.expectEqual(@as(usize, 1), stored.list.entries.len);
    try testing.expectEqualStrings("prior-model", stored.list.entries[0].id);
}

test "claude catalog: sweep removes stale temp folders and keeps fresh and unrelated ones" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const stale_name = TEMP_PREFIX ++ "0123456789abcdef";
    const fresh_name = TEMP_PREFIX ++ "fedcba9876543210";
    const other_name = "unrelated-folder";
    try tmp.dir.createDirPath(io, stale_name);
    try tmp.dir.createDirPath(io, fresh_name);
    try tmp.dir.createDirPath(io, other_name);

    const now = std.Io.Clock.real.now(io);
    const stale_now: std.Io.Timestamp = .{ .nanoseconds = now.nanoseconds + STALE_TEMP_AGE_NS + 1 };

    // At current time, nothing is old enough to be swept.
    sweep_stale_temp_dirs(io, root, now);
    _ = try tmp.dir.statFile(io, stale_name, .{});
    _ = try tmp.dir.statFile(io, fresh_name, .{});
    _ = try tmp.dir.statFile(io, other_name, .{});

    // Once past STALE_TEMP_AGE_NS, only `ymir-claude-catalog-*` folders are swept.
    sweep_stale_temp_dirs(io, root, stale_now);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stale_name, .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, fresh_name, .{}));
    _ = try tmp.dir.statFile(io, other_name, .{});
}

test "claude catalog: tokenSource none with apiKeySource refreshes successfully" {
    if (builtin.os.tag == .windows) return;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cat_dir = try std.fs.path.join(arena, &.{ root, "catalog" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    try std.Io.Dir.cwd().createDirPath(io, cat_dir);
    try std.Io.Dir.cwd().createDirPath(io, temp_base);

    const exe = try std.fs.path.join(arena, &.{ root, "claude-apikey" });
    const script =
        "#!/bin/sh\n" ++
        "read _line\n" ++
        "printf '{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":\"ymir_models\",\"response\":{\"claude_code_version\":\"2.1.336\"," ++
        "\"account\":{\"tokenSource\":\"none\",\"apiKeySource\":\"/login managed key\"}," ++
        "\"models\":[{\"value\":\"console-model\",\"displayName\":\"Console\"}]}}}\\n'\n";
    var file = try std.Io.Dir.cwd().createFile(io, exe, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    const guard: Guard = .{ .kind = .passthrough, .available = true };
    const outcome = try refresh(arena, io, &guard, .{ .ready = .{
        .exe_path = exe,
        .version = "2.1.336",
        .env = &env,
        .sandbox = .{ .temp_base = temp_base },
    } }, .{
        .dir = cat_dir,
        .key_tag = model_catalog.key_tag_of(""),
        .now_ms = 2_000,
        .lock_now_ms = 2_000,
        .mode = .now,
        .timeout_ms = 10_000,
    });
    try testing.expectEqual(Outcome.refreshed, outcome);

    const stored = (try model_catalog.read(arena, io, cat_dir, ROUTE)) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?model_catalog.Failure, null), stored.list.failure);
    try testing.expectEqual(@as(usize, 3), stored.list.entries.len);
    try testing.expectEqualStrings("console-model", stored.list.entries[0].id);
    try testing.expectEqualStrings("claude-opus-5-6", stored.list.entries[1].id);
    try testing.expectEqualStrings("claude-opus-5-5", stored.list.entries[2].id);
}

test "claude catalog: a pinned version that an alias resolves to is not listed twice" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const listed = [_]model_catalog.Entry{
        .{ .id = "opus", .name = "Opus", .window = 1_000_000, .resolved = "claude-opus-5-5" },
    };
    const entries = try with_pinned(arena_state.allocator(), &listed);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("opus", entries[0].id);
    try testing.expectEqualStrings("claude-opus-5-6", entries[1].id);
}
test "claude catalog: seatbelt keeps hidden sibling project denied while atomic rename works" {
    if (builtin.os.tag != .macos) return;
    const io = testing.io;
    const guard = guard_module.detect(testing.allocator, io, .seatbelt);
    if (!guard.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const claude_dir = try std.fs.path.join(arena, &.{ home, ".claude" });
    const hidden_proj = try std.fs.path.join(arena, &.{ home, ".claude.x" });
    const temp_base = try std.fs.path.join(arena, &.{ root, "tmpbase" });
    const bin_dir = try std.fs.path.join(arena, &.{ root, "bin" });
    for ([_][]const u8{ home, claude_dir, hidden_proj, temp_base, bin_dir }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const claude_json = try std.fs.path.join(arena, &.{ home, ".claude.json" });
    const proj_secret = try std.fs.path.join(arena, &.{ hidden_proj, "secret" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = claude_json, .data = "{}" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = proj_secret, .data = "secret\n" });

    const script = try arena.print(
        "#!/bin/sh\n" ++
            "read _line\n" ++
            "status='ok'\n" ++
            "ls '{s}' >/dev/null 2>&1 && status=\"$status,listed\"\n" ++
            "cat '{s}' >/dev/null 2>&1 && status=\"$status,read\"\n" ++
            "mv '{s}' '{s}/moved' 2>/dev/null && status=\"$status,moved\"\n" ++
            "cat '{s}/moved/secret' >/dev/null 2>&1 && status=\"$status,read-moved\"\n" ++
            "(echo '{{}}' > '{s}.tmp.$$' && mv '{s}.tmp.$$' '{s}') 2>/dev/null" ++
            " || status=\"$status,no-atomic\"\n" ++
            "printf '{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\"," ++
            "\"request_id\":\"ymir_models\",\"response\":{{\"claude_code_version\":\"%s\"," ++
            "\"models\":[{{\"value\":\"fable\",\"displayName\":\"Fable\"}}]}}}}}}\\n'" ++
            " \"$status\"\n",
        .{
            hidden_proj, proj_secret, hidden_proj, claude_dir,
            claude_dir,  claude_json, claude_json, claude_json,
        },
    );
    const exe = try std.fs.path.join(arena, &.{ bin_dir, "claude" });
    var file = try std.Io.Dir.cwd().createFile(io, exe, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);

    var env: std.process.Environ.Map = .init(arena);
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");

    const parsed = try fetch(arena, io, &guard, exe, &env, .{
        .home = home,
        .project = hidden_proj,
        .temp_base = temp_base,
    }, 10_000);
    try testing.expectEqualStrings("ok", parsed.version);
}
