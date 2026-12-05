//! Layer 1 (child process and lines): per-session 0700 folder lifecycle, `{folder_rel_home}`,
//! environment filtering with private `TMPDIR`, `agent_backend` sandbox profile launch through
//! `guard.spawn`, LF/CR stdout and stderr line splitting with 16 MiB stdout cap, queued
//! non-blocking stdin writes with 1 s stall stop, graceful stop (close stdin, 3 s grace, kill
//! process group, single exit event), and per-product `max_children` concurrency cap.

const BackendChild = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const c = std.c;
const descriptor = @import("descriptor.zig");
const Descriptor = descriptor.Descriptor;
const EnvSet = descriptor.EnvSet;
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const Token = Loop.Token;
const TimerId = Loop.TimerId;
const fd_module = @import("../loop/fd.zig");
const Fd = fd_module.Fd;
const process = @import("../process/root.zig");
const Child = process.Child;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Capabilities = guard_module.Capabilities;
const Profile = @import("../sandbox/profile.zig");
const McpServer = @import("mcp_server.zig");
const unix_socket = @import("../loop/unix_socket.zig");
const seatbelt = @import("../sandbox/seatbelt.zig");
const floor_paths = @import("../policy/layers.zig").floor_paths;
const lifeline = @import("../platform/lifeline.zig");
const paths = @import("../platform/paths.zig");
const private_store = @import("../store/private.zig");
const clock_module = @import("../clock.zig");
const Clock = clock_module.Clock;
const SystemClock = clock_module.SystemClock;
const test_options = @import("test_options");

const IS_WINDOWS = builtin.os.tag == .windows;
const IS_MACOS = builtin.os.tag == .macos;
const IS_LINUX = builtin.os.tag == .linux;

/// Maximum length in bytes of a single stdout line (after LF split, before CR strip).
pub const LINE_BYTES_MAX: usize = 16 << 20;
/// Maximum length in bytes of a single stderr line kept in memory.
pub const ERR_LINE_BYTES_MAX: usize = 1 << 20;
/// Maximum time a queued stdin write may remain blocked before stopping the child.
pub const STDIN_BLOCK_NS: u64 = 1 * std.time.ns_per_s;
/// Grace period after closing stdin before killing the process group.
pub const STOP_GRACE_NS: u64 = 3 * std.time.ns_per_s;

const READ_CHUNK_BYTES: usize = 64 * 1024;
const READS_PER_EVENT: u32 = 16;
const SEND_FLAGS: u32 = if (IS_LINUX) c.MSG.NOSIGNAL else 0;

/// Event loop tokens owned by one `BackendChild` starting at `token_base`:
/// - `0..3`: inner `process.Child` (`TOKEN_SPAN == 4`)
/// - `4`: `io_fd` (stdout read + stdin write)
/// - `5`: `err_fd` (stderr read)
/// - `6`: stdin blocked timer
/// - `7`: stop grace timer
pub const TOKEN_SPAN: Token = Child.TOKEN_SPAN + 4;
const PART_IO: Token = Child.TOKEN_SPAN + 0;
const PART_ERR: Token = Child.TOKEN_SPAN + 1;
const PART_STDIN_TIMER: Token = Child.TOKEN_SPAN + 2;
const PART_STOP_TIMER: Token = Child.TOKEN_SPAN + 3;

/// One file written into the session folder before the child starts.
pub const SessionFile = struct {
    /// Relative path inside the session folder (validated with `descriptor.valid_relative_file`).
    path: []const u8,
    content: []const u8,
};

/// Session folder owned by one child start (`<ymir_home>/backends/<id>/<session>`).
pub const SessionFolder = struct {
    folder: []u8,
    tmp_dir: []u8,

    pub fn cleanup(self: *const SessionFolder, io: std.Io) void {
        if (self.folder.len == 0) return;
        std.Io.Dir.cwd().deleteTree(io, self.folder) catch {};
    }

    pub fn deinit(self: *SessionFolder, gpa: Allocator) void {
        if (self.folder.len > 0) gpa.free(self.folder);
        if (self.tmp_dir.len > 0) gpa.free(self.tmp_dir);
        self.* = .{ .folder = &.{}, .tmp_dir = &.{} };
    }
};

/// Returns `folder` expressed relative to `home`, using `../` steps when `folder` lies outside
/// `home`. Both paths must be absolute.
pub fn folder_rel_home(
    gpa: Allocator,
    home: []const u8,
    folder_path: []const u8,
) error{ OutOfMemory, InvalidPath }![]u8 {
    if (home.len == 0 or folder_path.len == 0) return error.InvalidPath;
    if (home[0] != '/' or folder_path[0] != '/') return error.InvalidPath;

    const clean_home = trim_trailing_slashes(home);
    const clean_folder = trim_trailing_slashes(folder_path);

    if (std.mem.eql(u8, clean_folder, clean_home)) {
        return gpa.dupe(u8, ".");
    }
    if (std.mem.eql(u8, clean_home, "/")) {
        const rest = std.mem.trimStart(u8, clean_folder, "/");
        return gpa.dupe(u8, if (rest.len > 0) rest else ".");
    }
    if (std.mem.startsWith(u8, clean_folder, clean_home) and
        clean_folder.len > clean_home.len and
        clean_folder[clean_home.len] == '/')
    {
        return gpa.dupe(u8, clean_folder[clean_home.len + 1 ..]);
    }

    var up_steps: usize = 0;
    for (clean_home) |ch| {
        if (ch == '/') up_steps += 1;
    }
    const tail = std.mem.trimStart(u8, clean_folder, "/");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, up_steps * 3 + tail.len);
    for (0..up_steps) |_| {
        out.appendSliceAssumeCapacity("../");
    }
    if (tail.len > 0) {
        out.appendSliceAssumeCapacity(tail);
    } else if (out.items.len > 0 and out.items[out.items.len - 1] == '/') {
        out.items.len -= 1;
    }
    return out.toOwnedSlice(gpa);
}

fn trim_trailing_slashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') : (end -= 1) {}
    return path[0..end];
}

/// Validates a single folder segment (`backend_id` or `session_id`) so it cannot escape its parent.
pub fn valid_folder_component(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return true;
}

pub const FolderError = error{
    OutOfMemory,
    InvalidPath,
    CreateFailed,
};

/// Creates a fresh mode-0700 session folder at `<ymir_home>/backends/<backend_id>/<session_id>`
/// and its mode-0700 `tmp` subfolder, removing any previous folder at that path first.
pub fn prepare_session_folder(
    gpa: Allocator,
    io: std.Io,
    ymir_home: []const u8,
    backend_id: []const u8,
    session_id: []const u8,
) FolderError!SessionFolder {
    if (ymir_home.len == 0 or
        !valid_folder_component(backend_id) or
        !valid_folder_component(session_id))
    {
        return error.InvalidPath;
    }

    const parent = try std.fs.path.join(gpa, &.{ ymir_home, "backends", backend_id });
    defer gpa.free(parent);

    const folder_path = try std.fs.path.join(gpa, &.{ parent, session_id });
    errdefer gpa.free(folder_path);

    const tmp_path = try std.fs.path.join(gpa, &.{ folder_path, "tmp" });
    errdefer gpa.free(tmp_path);

    // Ensure `<ymir_home>/backends/<id>` exists before replacing the session folder.
    std.Io.Dir.cwd().createDirPath(io, parent) catch return error.CreateFailed;
    // Remove any stale session folder from an earlier start.
    std.Io.Dir.cwd().deleteTree(io, folder_path) catch {};

    try mkdir_private(folder_path);
    errdefer std.Io.Dir.cwd().deleteTree(io, folder_path) catch {};
    try mkdir_private(tmp_path);

    return .{
        .folder = folder_path,
        .tmp_dir = tmp_path,
    };
}

fn mkdir_private(path: []const u8) FolderError!void {
    if (IS_WINDOWS) return error.CreateFailed;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return error.InvalidPath;
    if (c.mkdir(path_z, 0o700) != 0) return error.CreateFailed;
    // Apply exact 0700 mode regardless of process umask.
    if (c.chmod(path_z, 0o700) != 0) return error.CreateFailed;
}

/// Writes `files` inside `folder`, creating intermediate subdirectories and setting owner-only
/// file permissions (0600). Rejects any path that does not stay strictly inside `folder`.
pub fn write_session_files(
    gpa: Allocator,
    io: std.Io,
    folder_path: []const u8,
    files: []const SessionFile,
) FolderError!void {
    for (files) |entry| {
        if (!descriptor.valid_relative_file(entry.path)) return error.InvalidPath;
        const full = try std.fs.path.join(gpa, &.{ folder_path, entry.path });
        defer gpa.free(full);
        if (std.fs.path.dirname(full)) |parent| {
            std.Io.Dir.cwd().createDirPath(io, parent) catch return error.CreateFailed;
        }
        var f = std.Io.Dir.cwd().createFile(io, full, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        }) catch return error.CreateFailed;
        defer f.close(io);
        f.writeStreamingAll(io, entry.content) catch return error.CreateFailed;
    }
}

/// Builds the child environment from `runner_env` by removing `TMPDIR`, `lifeline.OWNER_ENV`,
/// `desc.env_drop`, and `desc.env_drop_prefix`, then setting `TMPDIR=<tmp_dir>`, `desc.env_set`,
/// and any `extra_set` entries.
pub fn build_env(
    arena: Allocator,
    runner_env: *const std.process.Environ.Map,
    desc: *const Descriptor,
    tmp_dir_path: []const u8,
    extra_set: []const EnvSet,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;

    var it = runner_env.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (should_drop_env_key(key, desc, extra_set)) continue;
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ key, val }));
    }

    try out.append(arena, try std.fmt.allocPrint(arena, "TMPDIR={s}", .{tmp_dir_path}));

    for (desc.env_set) |item| {
        if (std.mem.eql(u8, item.key, "TMPDIR")) continue;
        if (has_env_set_key(extra_set, item.key)) continue;
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ item.key, item.value }));
    }
    for (extra_set) |item| {
        if (std.mem.eql(u8, item.key, "TMPDIR")) continue;
        try out.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ item.key, item.value }));
    }

    return out.items;
}

fn should_drop_env_key(
    key: []const u8,
    desc: *const Descriptor,
    extra_set: []const EnvSet,
) bool {
    if (std.mem.eql(u8, key, "TMPDIR")) return true;
    if (std.mem.eql(u8, key, lifeline.OWNER_ENV)) return true;
    for (desc.env_drop) |drop| {
        if (std.mem.eql(u8, key, drop)) return true;
    }
    for (desc.env_drop_prefix) |prefix| {
        if (std.mem.startsWith(u8, key, prefix)) return true;
    }
    if (has_env_set_key(desc.env_set, key)) return true;
    if (has_env_set_key(extra_set, key)) return true;
    return false;
}

fn has_env_set_key(items: []const EnvSet, key: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.key, key)) return true;
    }
    return false;
}

/// Builds the `agent_backend` sandbox profile: network open, writes confined to `folder`,
/// `sandbox_trees` and the shared writes (`temp`, its parent on macOS, `/tmp`, the home's
/// `Profile.CACHE_TREES` that exist), and the worktree read-only to the child. The shared
/// writes follow the reference, whose claude child profile gets them too
/// (`src/platform/sandbox.odin:66` at a0301b53d).
pub fn agent_backend_profile(
    arena: Allocator,
    io: std.Io,
    folder_path: []const u8,
    sandbox_trees: []const []const u8,
    home: []const u8,
    temp: []const u8,
) Allocator.Error!Profile {
    var write_roots: std.ArrayList([]const u8) = .empty;
    try write_roots.append(arena, try resolve_writable_path(arena, io, folder_path));
    if (temp.len > 0) {
        const resolved_temp = try resolve_writable_path(arena, io, temp);
        try write_roots.append(arena, resolved_temp);
        // macOS: the per-user folder above T/ holds C/ (the user cache folder).
        if (IS_MACOS) {
            if (std.fs.path.dirname(resolved_temp)) |parent| try write_roots.append(arena, parent);
        }
    }
    if (paths.real_path(arena, io, "/tmp")) |real_tmp| {
        try write_roots.append(arena, real_tmp);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    if (home.len > 0) {
        for (Profile.CACHE_TREES) |tree| {
            const cache = try std.fs.path.join(arena, &.{ home, tree });
            if (paths.real_path(arena, io, cache)) |real_cache| {
                try write_roots.append(arena, real_cache);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
    }

    var profile: Profile = .{
        .write_roots = write_roots.items,
        .write_named = write_roots.items,
        .net = .{ .mode = .on },
        .writes_open = false,
    };
    try set_own_trees(arena, io, &profile, sandbox_trees, home);
    return profile;
}

/// Sets the product's own trees (`sandbox_trees`, `~` expanded with `home`) on `profile`.
fn set_own_trees(
    arena: Allocator,
    io: std.Io,
    profile: *Profile,
    sandbox_trees: []const []const u8,
    home: []const u8,
) Allocator.Error!void {
    var own_resolved: std.ArrayList([]const u8) = .empty;
    var own_names: std.ArrayList([]const u8) = .empty;
    for (sandbox_trees) |raw_tree| {
        const expanded = try descriptor.expand_home_path(arena, raw_tree, home) orelse continue;
        if (expanded.len == 0) continue;
        const resolved = try resolve_writable_path(arena, io, expanded);
        try own_resolved.append(arena, resolved);
        try own_names.append(arena, expanded);
    }
    profile.set_own(own_resolved.items, own_names.items);
}

/// What a model proxy child must not see, and the binary it may still run.
pub const ProxyHidden = struct {
    /// The session's project folder (the launch folder); empty: none.
    project: []const u8,
    /// ymir's state folder; empty: none.
    state: []const u8,
    /// The product's binary (`argv[0]`): readable, also inside a hidden tree; empty: none.
    exe: []const u8 = "",
    /// The ymir-server binary that the child starts as its MCP bridge; empty: none.
    bridge_exe: []const u8 = "",
    /// The ssh agent socket (`SSH_AUTH_SOCK`): the agent signs as the user; empty: none.
    ssh_agent: []const u8 = "",
    /// The session's own MCP socket: the one `ymir-mcp-*` socket the child may connect to;
    /// empty: none.
    mcp_socket: []const u8 = "",
};

pub const ProxyProfileError = Allocator.Error || error{PathTooDeep};

/// macOS: the user's login keychain file, below the home folder. A program that keeps its
/// sign-in in the Keychain opens this file in its own process (agy 1.5.24 answers
/// "Authentication required" without it); securityd still decides which item it gets.
const LOGIN_KEYCHAIN: ?[]const u8 = if (IS_MACOS) "Library/Keychains/login.keychain-db" else null;

/// Builds the `model_proxy` sandbox profile. A model proxy is only a proxy (user decision
/// #9770): it gets no more than ymir's own runs. Reads: only the system trees
/// (`Profile.SYSTEM_READS`), the session folder, `sandbox_trees`, the binaries it runs and,
/// on macOS, the login keychain file.
/// Writes: only the session folder and `sandbox_trees`. Hidden (no read, write or socket
/// connect): the project with its git top and main checkout, also when it holds `home`,
/// ymir's state and the floor's `@ymir_state` and `@secrets` paths of `home`. After the hides,
/// the session folder and `sandbox_trees` (read and write), the binaries and the login
/// keychain file (read) are revealed again. The network stays open, but for the ssh agent
/// socket and the MCP sockets of other sessions. A path too deep for the profile gives
/// `error.PathTooDeep`.
pub fn model_proxy_profile(
    arena: Allocator,
    io: std.Io,
    folder_path: []const u8,
    sandbox_trees: []const []const u8,
    home: []const u8,
    hidden: ProxyHidden,
) ProxyProfileError!Profile {
    const folder_real = try resolve_writable_path(arena, io, folder_path);

    var candidates: std.ArrayList([]const u8) = .empty;
    if (hidden.project.len > 0) {
        const project = try resolve_writable_path(arena, io, hidden.project);
        const top = try Profile.git_top(arena, io, project);
        try candidates.append(arena, project);
        try candidates.append(arena, top.root);
        const common_is_git = std.mem.eql(u8, std.fs.path.basename(top.common), ".git");
        if (top.common.len > 0 and common_is_git) {
            if (std.fs.path.dirname(top.common)) |main| try candidates.append(arena, main);
        }
    }
    if (hidden.state.len > 0) {
        try candidates.append(arena, try resolve_writable_path(arena, io, hidden.state));
    }
    const floor = try floor_paths(arena, .{
        .home = home,
        .state = hidden.state,
        .project = hidden.project,
    });
    for (floor) |entry| {
        if (entry.set != .ymir_state and entry.set != .secrets) continue;
        const tree = Profile.glob_tree(entry.glob, false) orelse continue;
        try candidates.append(arena, try resolve_writable_path(arena, io, tree));
    }

    var hides: std.ArrayList(Profile.Hide) = .empty;
    for (candidates.items) |path| {
        if (std.mem.eql(u8, path, "/")) continue;
        if (hidden_by(hides.items, path)) continue;
        try hides.append(arena, .{ .path = path, .tree = true });
    }
    // The candidates are a fixed list: three project trees, the state and the floor's paths.
    assert(hides.items.len <= Profile.LIST_MAX);

    const write_roots = try arena.dupe([]const u8, &.{folder_real});
    var profile: Profile = .{
        .write_roots = write_roots,
        .write_named = write_roots,
        .hide = hides.items,
        .read_roots = Profile.SYSTEM_READS,
        .socket_prefixes_deny = &.{McpServer.SOCKET_FOLDER_PREFIX},
        .net = .{ .mode = .on },
        .writes_open = false,
    };
    try set_own_trees(arena, io, &profile, sandbox_trees, home);

    // The own trees open again too: a hidden project can hold `home`.
    var reveal: std.ArrayList(Profile.Reveal) = .empty;
    try reveal.append(arena, .{ .path = folder_real, .write = true });
    for (profile.own) |tree| try reveal.append(arena, .{ .path = tree, .write = true });
    for ([_][]const u8{ hidden.exe, hidden.bridge_exe }) |binary| {
        if (binary.len == 0) continue;
        if (paths.real_path(arena, io, binary)) |exe| {
            try reveal.append(arena, .{ .path = exe, .write = false });
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    if (LOGIN_KEYCHAIN) |relative| {
        if (std.fs.path.isAbsolute(home)) {
            const keychain = try std.fs.path.join(arena, &.{ home, relative });
            try reveal.append(arena, .{ .path = keychain, .write = false });
        }
    }
    profile.reveal = reveal.items;

    var sockets: []const []const u8 = &.{};
    if (std.fs.path.isAbsolute(hidden.ssh_agent)) {
        const socket = paths.real_path(arena, io, hidden.ssh_agent) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => hidden.ssh_agent,
        };
        sockets = try arena.dupe([]const u8, &.{socket});
    }
    profile.sockets_deny = sockets;
    if (std.fs.path.isAbsolute(hidden.mcp_socket)) {
        const own = paths.real_path(arena, io, hidden.mcp_socket) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => hidden.mcp_socket,
        };
        profile.sockets_allow = try arena.dupe([]const u8, &.{own});
    }
    try profile.check_depth();
    assert(profile.reveal.len >= 1);
    return profile;
}

fn hidden_by(hides: []const Profile.Hide, path: []const u8) bool {
    for (hides) |item| {
        if (Profile.in_tree(path, item.path)) return true;
    }
    return false;
}

/// The sandbox profile of a child in `folder`: a model proxy always gets its own; another
/// backend gets the `agent_backend` profile while the process sandbox is on; null: none.
fn child_profile(
    arena: Allocator,
    io: std.Io,
    desc: *const Descriptor,
    plan: *const Plan,
    folder_path: []const u8,
) ProxyProfileError!?Profile {
    return switch (desc.confinement) {
        .model_proxy => try model_proxy_profile(
            arena,
            io,
            folder_path,
            desc.sandbox_trees,
            plan.home,
            .{
                .project = plan.cwd,
                .state = plan.ymir_home,
                .exe = if (plan.argv.len > 0) plan.argv[0] else "",
                .bridge_exe = plan.bridge_exe,
                .ssh_agent = plan.runner_env.get("SSH_AUTH_SOCK") orelse "",
                .mcp_socket = plan.mcp_socket,
            },
        ),
        .session_switch => if (plan.sandbox_enabled)
            try agent_backend_profile(
                arena,
                io,
                folder_path,
                desc.sandbox_trees,
                plan.home,
                plan.runner_env.get("TMPDIR") orelse "",
            )
        else
            null,
    };
}

/// The refusal reason of a profile path too deep for the sandbox.
const DEPTH_WHY = std.fmt.comptimePrint(
    "a path of its sandbox profile is more than {d} folders deep",
    .{Profile.ANCESTORS_MAX},
);

/// The profile that a child spawns under: a model proxy never spawns without its profile.
fn spawn_profile(
    confinement: descriptor.Confinement,
    profile: ?*const Profile,
) error{SandboxMissing}!?*const Profile {
    return switch (confinement) {
        .session_switch => profile,
        .model_proxy => profile orelse error.SandboxMissing,
    };
}

/// True when `guard` wraps a child in an OS sandbox here.
fn sandbox_works(guard: *const Guard) bool {
    return guard.available and guard.kind != .passthrough;
}

/// Formats the refusal of a model proxy start where no OS sandbox works.
pub fn format_sandbox_refusal(buf: []u8, product: []const u8, why: []const u8) []const u8 {
    const reason = if (why.len > 0) why else "no sandbox backend was found";
    return std.mem.print(
        buf,
        "{s} runs only inside ymir's OS sandbox, and the sandbox does not work here: {s}",
        .{ product, reason },
    ) catch "the backend runs only inside ymir's OS sandbox, and the sandbox does not work here";
}

/// Resolves `path` to its canonical real path; if the leaf does not exist yet, resolves the
/// deepest existing ancestor and appends the remaining suffix so symlink prefixes such as
/// `/var` -> `/private/var` match kernel sandbox rules.
fn resolve_writable_path(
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
    while (cur.len > 1) {
        const base = std.fs.path.basename(cur);
        const parent = std.fs.path.dirname(cur) orelse break;
        try suffix_parts.append(arena, base);
        cur = trim_trailing_slashes(parent);
        if (paths.real_path(arena, io, cur)) |real_parent| {
            var full: std.ArrayList(u8) = .empty;
            try full.appendSlice(arena, real_parent);
            var i = suffix_parts.items.len;
            while (i > 0) {
                i -= 1;
                if (full.items.len == 0 or full.items[full.items.len - 1] != '/') {
                    try full.append(arena, '/');
                }
                try full.appendSlice(arena, suffix_parts.items[i]);
            }
            return full.items;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return arena.dupe(u8, path);
}

/// Formats the per-product concurrency cap error message.
pub fn format_cap_error(
    buf: []u8,
    product: []const u8,
    cap: u32,
) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}: {d} sessions run already; close one", .{ product, cap });
}

/// Formats the > 16 MiB stdout line error message.
pub fn format_line_limit_error(
    gpa: Allocator,
    product: []const u8,
) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s} sent a line over 16 MiB", .{product});
}

/// Per-product live child counter enforcing `max_children`.
pub const Limiter = struct {
    counts: std.StringHashMapUnmanaged(u32) = .empty,

    pub const AcquireError = error{
        OutOfMemory,
        TooManyChildren,
    };

    pub fn active(self: *const Limiter, id: []const u8) u32 {
        return self.counts.get(id) orelse 0;
    }

    pub fn acquire(
        self: *Limiter,
        gpa: Allocator,
        desc: *const Descriptor,
        cap_override: ?u32,
        err_buf: *[256]u8,
        err_msg: *[]const u8,
    ) AcquireError!void {
        const cap = cap_override orelse desc.max_children;
        const current = self.active(desc.id);
        if (current >= cap) {
            err_msg.* = format_cap_error(err_buf, desc.product, cap) catch desc.product;
            return error.TooManyChildren;
        }
        const gop = try self.counts.getOrPut(gpa, desc.id);
        if (!gop.found_existing) {
            errdefer _ = self.counts.remove(desc.id);
            gop.key_ptr.* = try gpa.dupe(u8, desc.id);
            gop.value_ptr.* = 0;
        }
        gop.value_ptr.* += 1;
    }

    pub fn release(self: *Limiter, id: []const u8) void {
        if (self.counts.getPtr(id)) |count| {
            assert(count.* > 0);
            count.* -= 1;
        }
    }

    pub fn deinit(self: *Limiter, gpa: Allocator) void {
        var it = self.counts.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
        }
        self.counts.deinit(gpa);
        self.* = .{};
    }
};

/// Result delivered once to `Callbacks.on_exit` after the child exits and streams finish.
pub const ExitInfo = struct {
    code: ?u32 = null,
    signal: ?u32 = null,
    failed_start: ?Child.StartFailure = null,
    stop_reason: ?[]const u8 = null,
};

pub const Callbacks = struct {
    ctx: ?*anyopaque = null,
    on_line: ?*const fn (ctx: ?*anyopaque, line: []const u8) void = null,
    on_err_line: ?*const fn (ctx: ?*anyopaque, line: []const u8) void = null,
    on_exit: ?*const fn (ctx: ?*anyopaque, info: ExitInfo) void = null,
};

/// Launch parameters for one backend child.
pub const Plan = struct {
    argv: []const []const u8,
    cwd: []const u8,
    ymir_home: []const u8,
    session_id: []const u8,
    home: []const u8,
    runner_env: *const std.process.Environ.Map,
    extra_env_set: []const EnvSet = &.{},
    files: []const SessionFile = &.{},
    /// The ymir-server binary that the child starts as its MCP bridge; empty: none.
    bridge_exe: []const u8 = "",
    /// The session's MCP socket, the only one a model proxy may connect to; empty: none.
    mcp_socket: []const u8 = "",
    guard: *const Guard,
    accepted: Capabilities = .empty,
    sandbox_enabled: bool = true,
    max_children_override: ?u32 = null,
    stdin_block_ns: u64 = STDIN_BLOCK_NS,
    stop_grace_ns: u64 = STOP_GRACE_NS,
    callbacks: Callbacks = .{},
};

pub const StartError = error{
    OutOfMemory,
    InvalidPath,
    CreateFailed,
    TooManyChildren,
    CapabilityMissing,
    PathUnresolved,
    SystemResources,
    WrongThread,
    UnsupportedPlatform,
    SandboxMissing,
};

pub const WriteError = error{
    OutOfMemory,
    Closed,
    SystemResources,
    WrongThread,
    TooManyTimers,
};

const StopState = enum {
    running,
    stopping,
    forced,
};

gpa: Allocator = undefined,
io: std.Io = undefined,
loop: *Loop = undefined,
token_base: Token = 0,
limiter: ?*Limiter = null,
limiter_held: bool = false,
backend_id: []u8 = &.{},
product_name: []u8 = &.{},
session_folder: SessionFolder = .{ .folder = &.{}, .tmp_dir = &.{} },
inner: Child = undefined,
inner_started: bool = false,
io_fd: Fd = fd_module.FD_NONE,
err_fd: Fd = fd_module.FD_NONE,
io_open: bool = false,
err_open: bool = false,
stdin_closed: bool = false,
write_watched: bool = false,
stdin_queue: std.ArrayList(u8) = .empty,
stdin_head: usize = 0,
stdin_timer: ?TimerId = null,
stop_timer: ?TimerId = null,
stdin_block_ns: u64 = STDIN_BLOCK_NS,
stop_grace_ns: u64 = STOP_GRACE_NS,
stdout_buf: std.ArrayList(u8) = .empty,
stderr_buf: std.ArrayList(u8) = .empty,
stop_state: StopState = .running,
stop_reason: ?[]u8 = null,
exit_emitted: bool = false,
callbacks: Callbacks = .{},
closed: bool = true,

/// Starts a backend child on `loop` through `guard.spawn`.
/// The `BackendChild` struct must not move in memory until `deinit`.
pub fn start(
    self: *BackendChild,
    gpa: Allocator,
    io: std.Io,
    loop: *Loop,
    limiter: ?*Limiter,
    desc: *const Descriptor,
    plan: Plan,
    token_base: Token,
    error_buf: *[256]u8,
    error_msg: *[]const u8,
) StartError!void {
    if (IS_WINDOWS) return error.UnsupportedPlatform;
    assert(token_base + TOKEN_SPAN - 1 <= Loop.TOKEN_MAX);
    error_msg.* = "";
    // A model proxy never runs outside its own sandbox: refuse before any folder or process.
    if (desc.confinement == .model_proxy and !sandbox_works(plan.guard)) {
        error_msg.* = format_sandbox_refusal(error_buf, desc.product, plan.guard.why);
        return error.SandboxMissing;
    }

    self.* = .{
        .gpa = gpa,
        .io = io,
        .loop = loop,
        .token_base = token_base,
        .limiter = limiter,
        .stdin_block_ns = plan.stdin_block_ns,
        .stop_grace_ns = plan.stop_grace_ns,
        .callbacks = plan.callbacks,
        .closed = false,
    };

    if (limiter) |lim| {
        try lim.acquire(gpa, desc, plan.max_children_override, error_buf, error_msg);
        self.limiter_held = true;
    }
    errdefer self.release_limiter();

    self.backend_id = try gpa.dupe(u8, desc.id);
    errdefer {
        gpa.free(self.backend_id);
        self.backend_id = &.{};
    }
    self.product_name = try gpa.dupe(u8, desc.product);
    errdefer {
        gpa.free(self.product_name);
        self.product_name = &.{};
    }

    self.session_folder = try prepare_session_folder(
        gpa,
        io,
        plan.ymir_home,
        desc.id,
        plan.session_id,
    );
    errdefer {
        self.session_folder.cleanup(io);
        self.session_folder.deinit(gpa);
    }

    try write_session_files(gpa, io, self.session_folder.folder, plan.files);

    const pair = try fd_module.stream_pair();
    errdefer fd_module.close(pair[0]);
    var child_io_open = true;
    errdefer if (child_io_open) fd_module.close(pair[1]);

    const err_pipe = try fd_module.pipe_cloexec();
    errdefer fd_module.close(err_pipe[0]);
    var child_err_open = true;
    errdefer if (child_err_open) fd_module.close(err_pipe[1]);

    try fd_module.set_nonblock(pair[0]);
    try fd_module.set_nonblock(err_pipe[0]);
    if (IS_MACOS) {
        const one: c_int = 1;
        _ = c.setsockopt(pair[0], c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env_entries = try build_env(
        arena,
        plan.runner_env,
        desc,
        self.session_folder.tmp_dir,
        plan.extra_env_set,
    );
    const profile = child_profile(
        arena,
        io,
        desc,
        &plan,
        self.session_folder.folder,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathTooDeep => {
            error_msg.* = format_sandbox_refusal(error_buf, desc.product, DEPTH_WHY);
            return error.SandboxMissing;
        },
    };
    const model_proxy = desc.confinement == .model_proxy;
    const built = if (profile) |*p| p else null;
    const spawn_with = spawn_profile(desc.confinement, built) catch |err| {
        const why = "no sandbox profile was built";
        error_msg.* = format_sandbox_refusal(error_buf, desc.product, why);
        return err;
    };

    var missing: Capabilities = .empty;
    guard_module.spawn(
        &self.inner,
        gpa,
        loop,
        plan.guard,
        .{
            .profile = spawn_with,
            .options = .{
                .argv = plan.argv,
                .env = env_entries,
                // A model proxy starts in its private session folder, not in the project.
                .cwd = if (model_proxy) self.session_folder.folder else plan.cwd,
                .stdio = .{
                    .in_out = pair[1],
                    .err = err_pipe[1],
                },
            },
            // A model proxy accepts no missing capability: its profile holds, or it does not start.
            .accepted = if (model_proxy) .empty else plan.accepted,
        },
        token_base,
        &missing,
    ) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.CapabilityMissing => error.CapabilityMissing,
            error.PathUnresolved => error.PathUnresolved,
        };
    };
    self.inner_started = true;
    errdefer {
        self.inner.deinit();
        self.inner_started = false;
    }

    // Parent closes the child ends immediately after spawn.
    fd_module.close(pair[1]);
    child_io_open = false;
    fd_module.close(err_pipe[1]);
    child_err_open = false;

    self.io_fd = pair[0];
    self.err_fd = err_pipe[0];
    self.io_open = true;
    self.err_open = true;

    try loop.watch_fd(self.io_fd, .{ .read = true, .write = false }, token_base + PART_IO);
    errdefer loop.unwatch_fd(self.io_fd) catch {};
    try loop.watch_fd(self.err_fd, .{ .read = true, .write = false }, token_base + PART_ERR);
    errdefer loop.unwatch_fd(self.err_fd) catch {};

    // If process.Child failed synchronously at start, close streams and emit exit once.
    if (self.inner.end != null) {
        self.close_io();
        self.close_err();
        self.maybe_emit_exit();
    }
}

pub fn folder(self: *const BackendChild) []const u8 {
    return self.session_folder.folder;
}

pub fn tmp_dir(self: *const BackendChild) []const u8 {
    return self.session_folder.tmp_dir;
}

pub fn owns(self: *const BackendChild, token: Token) bool {
    return token >= self.token_base and token < self.token_base + TOKEN_SPAN;
}

pub fn done(self: *const BackendChild) bool {
    return self.exit_emitted;
}

/// Queues one line (without trailing LF) to the child's stdin and flushes non-blockingly.
/// If a write stays blocked longer than `stdin_block_ns`, the child is stopped.
pub fn write_line(self: *BackendChild, line: []const u8) WriteError!void {
    if (self.closed or !self.io_open or self.stdin_closed or self.stop_state != .running) {
        return error.Closed;
    }
    try self.stdin_queue.ensureUnusedCapacity(self.gpa, line.len + 1);
    self.stdin_queue.appendSliceAssumeCapacity(line);
    self.stdin_queue.appendAssumeCapacity('\n');
    try self.flush_stdin();
}

/// Gracefully stops the child: closes stdin (half-close), waits `stop_grace_ns` (default 3 s),
/// then kills the process group. Idempotent.
pub fn stop(self: *BackendChild) void {
    if (self.closed or self.exit_emitted or self.stop_state != .running) return;
    self.stop_state = .stopping;

    // Drop any unsent stdin bytes and half-close write direction so child sees stdin EOF while
    // stdout remains readable until the child finishes or grace expires.
    self.clear_stdin_queue();
    if (!IS_WINDOWS and self.io_open and !self.stdin_closed) {
        _ = c.shutdown(self.io_fd, c.SHUT.WR);
        self.stdin_closed = true;
    }
    if (self.inner_started and self.inner.end == null and self.stop_timer == null) {
        self.stop_timer = self.loop.timer_after(
            self.stop_grace_ns,
            self.token_base + PART_STOP_TIMER,
        ) catch blk: {
            self.inner.kill();
            break :blk null;
        };
    }
}

/// Routes one loop event belonging to `[token_base, token_base + TOKEN_SPAN)`.
pub fn handle(self: *BackendChild, ev: Event) void {
    assert(self.owns(ev.token));
    if (self.closed) return;

    if (self.inner_started and self.inner.owns(ev.token)) {
        self.inner.handle(ev);
        if (self.inner.end != null) {
            self.cancel_stop_timer();
            self.cancel_stdin_timer();
            if (self.stop_state == .forced) {
                self.drain_err_nonblocking();
                self.close_err();
            }
            self.maybe_emit_exit();
        }
        return;
    }

    switch (ev.token - self.token_base) {
        PART_IO => {
            switch (ev.kind) {
                .writable => {
                    if (self.io_open) {
                        self.flush_stdin() catch {
                            self.force_stop_text("stdin write watch failed");
                        };
                    }
                },
                .readable => {
                    if (self.io_open) {
                        self.read_stdout();
                    }
                },
                else => {},
            }
            self.maybe_emit_exit();
        },
        PART_ERR => {
            if (self.err_open) {
                self.read_stderr();
            }
            self.maybe_emit_exit();
        },
        PART_STDIN_TIMER => {
            self.stdin_timer = null;
            if (self.stdin_pending_len() > 0 and self.stop_state != .forced) {
                const msg = std.fmt.allocPrint(
                    self.gpa,
                    "{s} blocked stdin write for over 1 s",
                    .{self.product_name},
                ) catch null;
                self.force_stop_owned(msg);
            }
        },
        PART_STOP_TIMER => {
            self.stop_timer = null;
            if (self.inner_started and self.inner.end == null) {
                self.inner.kill();
            }
        },
        else => unreachable,
    }
}

/// Closes all handles, reaps the child if still alive, releases the limiter slot, and deletes
/// the session folder. Idempotent.
pub fn close(self: *BackendChild) void {
    if (self.closed) return;
    self.closed = true;

    self.cancel_stdin_timer();
    self.cancel_stop_timer();
    self.close_io();
    self.close_err();
    if (self.inner_started) {
        self.inner.deinit();
        self.inner_started = false;
    }
    self.release_limiter();
    self.session_folder.cleanup(self.io);
}

pub fn deinit(self: *BackendChild) void {
    self.close();
    self.session_folder.deinit(self.gpa);
    self.stdin_queue.deinit(self.gpa);
    self.stdout_buf.deinit(self.gpa);
    self.stderr_buf.deinit(self.gpa);
    if (self.stop_reason) |reason| {
        self.gpa.free(reason);
        self.stop_reason = null;
    }
    if (self.backend_id.len > 0) {
        self.gpa.free(self.backend_id);
        self.backend_id = &.{};
    }
    if (self.product_name.len > 0) {
        self.gpa.free(self.product_name);
        self.product_name = &.{};
    }
}

fn stdin_pending_len(self: *const BackendChild) usize {
    return self.stdin_queue.items.len - self.stdin_head;
}

fn clear_stdin_queue(self: *BackendChild) void {
    self.stdin_queue.clearRetainingCapacity();
    self.stdin_head = 0;
    self.cancel_stdin_timer();
    self.set_write_watch(false) catch {};
}

const WatchError = error{ WrongThread, SystemResources };

fn set_write_watch(self: *BackendChild, want_write: bool) WatchError!void {
    // `start` refuses on Windows, so no stream is open; the loop has no fd readiness there.
    if (IS_WINDOWS) return;
    if (!self.io_open or self.write_watched == want_write) return;
    try self.loop.watch_fd(
        self.io_fd,
        .{ .read = true, .write = want_write },
        self.token_base + PART_IO,
    );
    self.write_watched = want_write;
}

fn flush_stdin(self: *BackendChild) WriteError!void {
    // `start` refuses on Windows, so no stdin stream is open there.
    if (IS_WINDOWS) return;
    if (!self.io_open or self.stdin_closed) return;
    var progressed = false;
    while (self.stdin_head < self.stdin_queue.items.len) {
        const remaining = self.stdin_queue.items[self.stdin_head..];
        const rc = c.send(self.io_fd, remaining.ptr, remaining.len, SEND_FLAGS);
        if (rc > 0) {
            self.stdin_head += @intCast(rc);
            progressed = true;
            continue;
        }
        const err = errno_now();
        if (err == .INTR) continue;
        if (err == .AGAIN) break;
        // Peer closed stdin or socket reset.
        self.clear_stdin_queue();
        self.stdin_closed = true;
        return;
    }

    if (self.stdin_head == self.stdin_queue.items.len) {
        self.stdin_queue.clearRetainingCapacity();
        self.stdin_head = 0;
        self.cancel_stdin_timer();
        try self.set_write_watch(false);
        return;
    }

    // Compact consumed prefix when half or more has been sent.
    if (self.stdin_head > 0 and self.stdin_head * 2 >= self.stdin_queue.items.len) {
        const rest = self.stdin_queue.items.len - self.stdin_head;
        @memmove(self.stdin_queue.items[0..rest], self.stdin_queue.items[self.stdin_head..]);
        self.stdin_queue.items.len = rest;
        self.stdin_head = 0;
    }

    try self.set_write_watch(true);
    if (progressed or self.stdin_timer == null) {
        self.cancel_stdin_timer();
        self.stdin_timer = try self.loop.timer_after(
            self.stdin_block_ns,
            self.token_base + PART_STDIN_TIMER,
        );
    }
}

fn read_stdout(self: *BackendChild) void {
    var chunk: [READ_CHUNK_BYTES]u8 = undefined;
    var reads: u32 = 0;
    while (reads < READS_PER_EVENT and self.io_open) : (reads += 1) {
        const rc = c.read(self.io_fd, &chunk, chunk.len);
        if (rc > 0) {
            const bytes = chunk[0..@intCast(rc)];
            self.feed_stdout(bytes);
            continue;
        }
        if (rc == 0) {
            // EOF: discard any incomplete mid-line bytes cleanly.
            self.stdout_buf.clearRetainingCapacity();
            self.close_io();
            return;
        }
        const err = errno_now();
        if (err == .INTR) continue;
        if (err == .AGAIN) return;
        self.stdout_buf.clearRetainingCapacity();
        self.close_io();
        return;
    }
}

fn feed_stdout(self: *BackendChild, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0 and self.io_open) {
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const segment = rest[0..nl];
            rest = rest[nl + 1 ..];

            const raw_len = self.stdout_buf.items.len + segment.len;
            const cr_strip: usize = if (segment.len > 0 and segment[segment.len - 1] == '\r')
                1
            else if (segment.len == 0 and self.stdout_buf.items.len > 0 and
                self.stdout_buf.items[self.stdout_buf.items.len - 1] == '\r')
                1
            else
                0;
            if (raw_len - cr_strip > LINE_BYTES_MAX) {
                self.trigger_line_limit();
                return;
            }

            if (self.stdout_buf.items.len == 0) {
                const line = segment[0 .. segment.len - cr_strip];
                if (self.callbacks.on_line) |cb| cb(self.callbacks.ctx, line);
            } else {
                self.stdout_buf.appendSlice(self.gpa, segment) catch {
                    self.force_stop_text("out of memory reading stdout");
                    return;
                };
                const total = self.stdout_buf.items.len;
                const line = self.stdout_buf.items[0 .. total - cr_strip];
                if (self.callbacks.on_line) |cb| cb(self.callbacks.ctx, line);
                self.stdout_buf.clearRetainingCapacity();
            }
        } else {
            // No newline yet; allow one trailing CR byte until LF decides whether it strips.
            if (self.stdout_buf.items.len + rest.len > LINE_BYTES_MAX + 1) {
                self.trigger_line_limit();
                return;
            }
            self.stdout_buf.appendSlice(self.gpa, rest) catch {
                self.force_stop_text("out of memory reading stdout");
                return;
            };
            return;
        }
    }
}

fn trigger_line_limit(self: *BackendChild) void {
    const msg = format_line_limit_error(self.gpa, self.product_name) catch null;
    self.force_stop_owned(msg);
}

fn read_stderr(self: *BackendChild) void {
    var chunk: [READ_CHUNK_BYTES]u8 = undefined;
    var reads: u32 = 0;
    while (reads < READS_PER_EVENT and self.err_open) : (reads += 1) {
        const rc = c.read(self.err_fd, &chunk, chunk.len);
        if (rc > 0) {
            self.feed_stderr(chunk[0..@intCast(rc)]);
            continue;
        }
        if (rc == 0) {
            self.flush_stderr_tail();
            self.close_err();
            return;
        }
        const err = errno_now();
        if (err == .INTR) continue;
        if (err == .AGAIN) return;
        self.flush_stderr_tail();
        self.close_err();
        return;
    }
}

fn drain_err_nonblocking(self: *BackendChild) void {
    if (!self.err_open) return;
    self.read_stderr();
}

fn feed_stderr(self: *BackendChild, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const segment = rest[0..nl];
            rest = rest[nl + 1 ..];

            if (self.stderr_buf.items.len == 0) {
                const clipped = segment[0..@min(segment.len, ERR_LINE_BYTES_MAX)];
                const line = strip_trailing_cr(clipped);
                if (self.callbacks.on_err_line) |cb| cb(self.callbacks.ctx, line);
            } else {
                const room = ERR_LINE_BYTES_MAX -| self.stderr_buf.items.len;
                if (room > 0) {
                    const take = segment[0..@min(room, segment.len)];
                    self.stderr_buf.appendSlice(self.gpa, take) catch {};
                }
                const line = strip_trailing_cr(self.stderr_buf.items);
                if (self.callbacks.on_err_line) |cb| cb(self.callbacks.ctx, line);
                self.stderr_buf.clearRetainingCapacity();
            }
        } else {
            const room = ERR_LINE_BYTES_MAX -| self.stderr_buf.items.len;
            if (room > 0) {
                self.stderr_buf.appendSlice(self.gpa, rest[0..@min(room, rest.len)]) catch {};
            }
            return;
        }
    }
}

fn flush_stderr_tail(self: *BackendChild) void {
    if (self.stderr_buf.items.len == 0) return;
    const line = strip_trailing_cr(self.stderr_buf.items);
    if (line.len > 0) {
        if (self.callbacks.on_err_line) |cb| cb(self.callbacks.ctx, line);
    }
    self.stderr_buf.clearRetainingCapacity();
}

fn strip_trailing_cr(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

fn force_stop_text(self: *BackendChild, text: []const u8) void {
    const owned = self.gpa.dupe(u8, text) catch null;
    self.force_stop_owned(owned);
}

fn force_stop_owned(self: *BackendChild, reason: ?[]u8) void {
    if (self.stop_reason == null) {
        self.stop_reason = reason;
    } else if (reason) |r| {
        self.gpa.free(r);
    }
    self.stop_state = .forced;
    self.stdout_buf.clearRetainingCapacity();
    self.clear_stdin_queue();
    self.cancel_stop_timer();
    self.close_io();
    if (self.inner_started and self.inner.end == null) {
        self.inner.kill();
    } else if (self.inner_started and self.inner.end != null) {
        self.close_err();
    }
    self.maybe_emit_exit();
}

fn maybe_emit_exit(self: *BackendChild) void {
    if (self.exit_emitted or !self.inner_started) return;
    const end = self.inner.end orelse return;
    if (self.io_open or self.err_open) return;

    self.exit_emitted = true;
    self.cancel_stdin_timer();
    self.cancel_stop_timer();
    self.release_limiter();

    var info: ExitInfo = .{ .stop_reason = self.stop_reason };
    switch (end) {
        .exited => |code| info.code = code,
        .signaled => |sig| info.signal = sig,
        .crashed => |code| info.code = code,
        .failed_start => |failure| info.failed_start = failure,
    }
    if (self.callbacks.on_exit) |cb| cb(self.callbacks.ctx, info);
}

fn close_io(self: *BackendChild) void {
    if (IS_WINDOWS) return;
    if (!self.io_open) return;
    self.io_open = false;
    self.write_watched = false;
    self.stdin_closed = true;
    self.loop.unwatch_fd(self.io_fd) catch {};
    fd_module.close(self.io_fd);
    self.io_fd = fd_module.FD_NONE;
}

fn close_err(self: *BackendChild) void {
    if (IS_WINDOWS) return;
    if (!self.err_open) return;
    self.err_open = false;
    self.loop.unwatch_fd(self.err_fd) catch {};
    fd_module.close(self.err_fd);
    self.err_fd = fd_module.FD_NONE;
}

fn cancel_stdin_timer(self: *BackendChild) void {
    if (self.stdin_timer) |id| {
        _ = self.loop.timer_cancel(id) catch {};
        self.stdin_timer = null;
    }
}

fn cancel_stop_timer(self: *BackendChild) void {
    if (self.stop_timer) |id| {
        _ = self.loop.timer_cancel(id) catch {};
        self.stop_timer = null;
    }
}

fn release_limiter(self: *BackendChild) void {
    if (!self.limiter_held) return;
    self.limiter_held = false;
    if (self.limiter) |lim| lim.release(self.backend_id);
}

fn errno_now() c.E {
    return @fromBackingInt(@as(u16, @intCast(c._errno().*)));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestCollector = struct {
    gpa: Allocator,
    lines: std.ArrayList([]u8) = .empty,
    err_lines: std.ArrayList([]u8) = .empty,
    exit_count: u32 = 0,
    exit_info: ExitInfo = .{},
    exit_reason_copy: ?[]u8 = null,

    fn callbacks(self: *TestCollector) Callbacks {
        return .{
            .ctx = self,
            .on_line = on_line_cb,
            .on_err_line = on_err_line_cb,
            .on_exit = on_exit_cb,
        };
    }

    fn on_line_cb(raw: ?*anyopaque, line: []const u8) void {
        const self: *TestCollector = @ptrCast(@alignCast(raw.?));
        const copy = self.gpa.dupe(u8, line) catch @panic("oom");
        self.lines.append(self.gpa, copy) catch @panic("oom");
    }

    fn on_err_line_cb(raw: ?*anyopaque, line: []const u8) void {
        const self: *TestCollector = @ptrCast(@alignCast(raw.?));
        const copy = self.gpa.dupe(u8, line) catch @panic("oom");
        self.err_lines.append(self.gpa, copy) catch @panic("oom");
    }

    fn on_exit_cb(raw: ?*anyopaque, info: ExitInfo) void {
        const self: *TestCollector = @ptrCast(@alignCast(raw.?));
        self.exit_count += 1;
        self.exit_info = info;
        if (info.stop_reason) |reason| {
            if (self.exit_reason_copy) |old| self.gpa.free(old);
            self.exit_reason_copy = self.gpa.dupe(u8, reason) catch @panic("oom");
            self.exit_info.stop_reason = self.exit_reason_copy;
        }
    }

    fn deinit(self: *TestCollector) void {
        for (self.lines.items) |l| self.gpa.free(l);
        self.lines.deinit(self.gpa);
        for (self.err_lines.items) |l| self.gpa.free(l);
        self.err_lines.deinit(self.gpa);
        if (self.exit_reason_copy) |r| self.gpa.free(r);
    }
};

fn test_descriptor(sandbox_trees: []const []const u8) Descriptor {
    return .{
        .id = "test-backend",
        .product = "TestBackend",
        .exe_names = &.{"fake-backend"},
        .version_args = &.{"--version"},
        .min_version = .{ .major = 1, .minor = 0, .patch = 0 },
        .wire = .stream_json,
        .env_drop = &.{ "SECRET_KEY", "DROPPED_VAR" },
        .env_drop_prefix = &.{"DROP_PREFIX_"},
        .env_set = &.{
            .{ .key = "BACKEND_SET", .value = "yes" },
            .{ .key = "OVERRIDE_ME", .value = "from-descriptor" },
        },
        .tool_name = "mcp__ymir__codemode",
        .login_hint = "test login",
        .rules_place = .system,
        .max_children = 2,
        .sandbox_trees = sandbox_trees,
        .levers = descriptor.Levers.ALL,
    };
}

fn passthrough_guard() Guard {
    return .{ .kind = .passthrough, .available = false };
}

fn fake_backend_exe(gpa: Allocator, io: std.Io) ![]u8 {
    return paths.real_path(gpa, io, test_options.fake_backend);
}

fn drive_until_done(loop: *Loop, child: *BackendChild, timeout_ms: u64) !void {
    const deadline = loop.now_ns() + timeout_ms * std.time.ns_per_ms;
    var events: [32]Event = undefined;
    while (!child.done()) {
        const now = loop.now_ns();
        if (now >= deadline) return error.TimedOut;
        const ready = try loop.wait(&events, 50 * std.time.ns_per_ms);
        for (ready) |ev| {
            if (child.owns(ev.token)) child.handle(ev);
        }
    }
}

fn drive_until_lines(
    loop: *Loop,
    child: *BackendChild,
    collector: *const TestCollector,
    want: usize,
    timeout_ms: u64,
) !void {
    const deadline = loop.now_ns() + timeout_ms * std.time.ns_per_ms;
    var events: [32]Event = undefined;
    while (collector.lines.items.len < want and !child.done()) {
        const now = loop.now_ns();
        if (now >= deadline) return error.TimedOut;
        const ready = try loop.wait(&events, 50 * std.time.ns_per_ms);
        for (ready) |ev| {
            if (child.owns(ev.token)) child.handle(ev);
        }
    }
}

// no reference test: rg -l agy_cli_prepare at a0301b53d returned no files
test "backend_child: folder_rel_home inside, equal to, and outside HOME" {
    const gpa = std.testing.allocator;

    const inside = try folder_rel_home(
        gpa,
        "/Users/alice",
        "/Users/alice/.ymir/backends/antigravity/s1",
    );
    defer gpa.free(inside);
    try std.testing.expectEqualStrings(".ymir/backends/antigravity/s1", inside);

    const same = try folder_rel_home(gpa, "/Users/alice/", "/Users/alice");
    defer gpa.free(same);
    try std.testing.expectEqualStrings(".", same);

    const outside = try folder_rel_home(
        gpa,
        "/Users/alice",
        "/var/tmp/ymir/backends/antigravity/s1",
    );
    defer gpa.free(outside);
    try std.testing.expectEqualStrings("../../var/tmp/ymir/backends/antigravity/s1", outside);

    const deeper = try folder_rel_home(gpa, "/home/bob/work", "/tmp/s2");
    defer gpa.free(deeper);
    try std.testing.expectEqualStrings("../../../tmp/s2", deeper);

    try std.testing.expectError(error.InvalidPath, folder_rel_home(gpa, "relative", "/tmp/a"));
    try std.testing.expectError(error.InvalidPath, folder_rel_home(gpa, "/Users/alice", "rel"));
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: session folder is 0700, fresh on start, and cleaned on close" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    // Pre-create a stale file in the target session folder to verify start replaces it fresh.
    const stale_dir = try std.fs.path.join(
        gpa,
        &.{ tmp_root, "backends", "test-backend", "sess-1" },
    );
    defer gpa.free(stale_dir);
    try std.Io.Dir.cwd().createDirPath(io, stale_dir);
    const stale_file = try std.fs.path.join(gpa, &.{ stale_dir, "stale.txt" });
    defer gpa.free(stale_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_file, .data = "old" });

    var sf = try prepare_session_folder(gpa, io, tmp_root, "test-backend", "sess-1");
    defer sf.deinit(gpa);

    // Stale file is gone; folder and tmp subfolder exist with mode 0700.
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, stale_file, .{}),
    );
    if (!IS_WINDOWS) {
        var f_buf: [std.fs.max_path_bytes]u8 = undefined;
        const f_z = try std.mem.printSentinel(&f_buf, "{s}", .{sf.folder}, 0);
        try std.testing.expect(private_store.own_closed_folder(f_z));
        var t_buf: [std.fs.max_path_bytes]u8 = undefined;
        const t_z = try std.mem.printSentinel(&t_buf, "{s}", .{sf.tmp_dir}, 0);
        try std.testing.expect(private_store.own_closed_folder(t_z));
    }

    // Invalid components are refused.
    try std.testing.expectError(
        error.InvalidPath,
        prepare_session_folder(gpa, io, tmp_root, "../escape", "sess-1"),
    );
    try std.testing.expectError(
        error.InvalidPath,
        prepare_session_folder(gpa, io, tmp_root, "test-backend", "a/b"),
    );

    sf.cleanup(io);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, sf.folder, .{}),
    );
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: echo lines strip CR, deliver stderr, and clean session folder on close" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const desc = test_descriptor(&.{});
    const guard = passthrough_guard();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "echo" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "echo-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    const folder_copy = try gpa.dupe(u8, child.folder());
    defer gpa.free(folder_copy);

    try child.write_line("hello");
    try child.write_line("CRLF:windows-line");
    try child.write_line("ERR:sign-in-link");
    try drive_until_lines(&loop, &child, &collector, 3, 5000);

    try std.testing.expectEqual(@as(usize, 3), collector.lines.items.len);
    try std.testing.expectEqualStrings("echo:hello", collector.lines.items[0]);
    try std.testing.expectEqualStrings("echo:windows-line", collector.lines.items[1]);
    try std.testing.expectEqualStrings("echo:ERR:sign-in-link", collector.lines.items[2]);

    child.stop();
    try drive_until_done(&loop, &child, 5000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expectEqual(@as(?u32, 0), collector.exit_info.code);
    try std.testing.expectEqual(@as(usize, 1), collector.err_lines.items.len);
    try std.testing.expectEqualStrings("err:sign-in-link", collector.err_lines.items[0]);

    child.close();
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, folder_copy, .{}),
    );
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: crash mid-line delivers complete lines and single exit event" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    const desc = test_descriptor(&.{});
    const guard = passthrough_guard();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "crash_mid_line" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "crash-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    try drive_until_done(&loop, &child, 5000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expectEqual(@as(?u32, 7), collector.exit_info.code);
    try std.testing.expectEqual(@as(usize, 1), collector.lines.items.len);
    try std.testing.expectEqualStrings("before-crash", collector.lines.items[0]);
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: stdout flood delivers every line in order" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    const desc = test_descriptor(&.{});
    const guard = passthrough_guard();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "flood", "1500" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "flood-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    try drive_until_done(&loop, &child, 10_000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expectEqual(@as(?u32, 0), collector.exit_info.code);
    try std.testing.expectEqual(@as(usize, 1500), collector.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, collector.lines.items[0], "line-0:"));
    try std.testing.expect(std.mem.startsWith(u8, collector.lines.items[1499], "line-1499:"));
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: stdout line over 16 MiB stops child with exact product error" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    const desc = test_descriptor(&.{});
    const guard = passthrough_guard();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "over_16mib" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "huge-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    try drive_until_done(&loop, &child, 10_000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expectEqual(@as(usize, 1), collector.lines.items.len);
    try std.testing.expectEqualStrings("ok-before-huge", collector.lines.items[0]);
    try std.testing.expect(collector.exit_info.stop_reason != null);
    try std.testing.expectEqualStrings(
        "TestBackend sent a line over 16 MiB",
        collector.exit_info.stop_reason.?,
    );
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: blocked stdin write stops child after timeout" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(@as(u64, 1 * std.time.ns_per_s), STDIN_BLOCK_NS);
    try std.testing.expectEqual(@as(u64, 3 * std.time.ns_per_s), STOP_GRACE_NS);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    const desc = test_descriptor(&.{});
    const guard = passthrough_guard();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "block_stdin" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "block-stdin-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
        .stdin_block_ns = 150 * std.time.ns_per_ms,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    try drive_until_lines(&loop, &child, &collector, 1, 5000);
    try std.testing.expectEqualStrings("ready", collector.lines.items[0]);

    // Queue enough bytes to saturate the socketpair buffer while the child never reads stdin.
    const payload = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(payload);
    @memset(payload, 'z');
    for (0..32) |_| {
        child.write_line(payload) catch break;
    }

    try drive_until_done(&loop, &child, 5000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expect(collector.exit_info.stop_reason != null);
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: stop kills process group after grace and emits single exit event" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    const pid_file = try std.fs.path.join(gpa, &.{ tmp_root, "grandchild.pid" });
    defer gpa.free(pid_file);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    const desc = test_descriptor(&.{});
    const guard = passthrough_guard();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "ignore_stdin_close_group", pid_file },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "group-kill-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
        .stop_grace_ns = 150 * std.time.ns_per_ms,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    try drive_until_lines(&loop, &child, &collector, 1, 5000);
    try std.testing.expectEqualStrings("ready", collector.lines.items[0]);

    const pid_bytes = try std.Io.Dir.cwd().readFileAlloc(io, pid_file, gpa, .limited(64));
    defer gpa.free(pid_bytes);
    const trimmed_pid = std.mem.trim(u8, pid_bytes, " \r\n\t");
    const grandchild_pid = try std.fmt.parseInt(c.pid_t, trimmed_pid, 10);
    const probe_sig: c.SIG = @fromBackingInt(@intCast(0));
    try std.testing.expectEqual(@as(c_int, 0), c.kill(grandchild_pid, probe_sig));

    // Repeated stop() calls remain idempotent and yield a single exit event.
    child.stop();
    child.stop();
    try drive_until_done(&loop, &child, 5000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expect(collector.exit_info.signal != null);

    // Wait via loop process watch for the SIGKILLed grandchild to exit.
    if (c.kill(grandchild_pid, probe_sig) == 0) {
        if (try loop.watch_process(grandchild_pid, 999)) |watch| {
            defer loop.unwatch_process(watch) catch |err|
                std.log.warn("backend child test: unwatch_process: {t}", .{err});
            var events: [4]Loop.Event = undefined;
            const got = try loop.wait(&events, 5 * std.time.ns_per_s);
            try std.testing.expect(got.len > 0);
        }
    }
}

// reference: src/platform/sandbox.odin:197 (sandbox_sbpl adds sandbox_shared_writes to every
// profile, the claude child's too: src/agent_core/policy_claude.odin:185); the list is
// src/platform/sandbox.odin:66 (the temp folder, its parent on macOS, /tmp, the caches that exist).
test "backend_child: agent_backend profile writes the shared temp folders and caches" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try std.fs.path.join(arena, &.{ tmp_root, "home" });
    const cache = try std.fs.path.join(arena, &.{ home, ".cache" });
    const library_caches = try std.fs.path.join(arena, &.{ home, "Library", "Caches" });
    const npm = try std.fs.path.join(arena, &.{ home, ".npm" });
    const temp_parent = try std.fs.path.join(arena, &.{ tmp_root, "per_user" });
    const temp = try std.fs.path.join(arena, &.{ temp_parent, "T" });
    const session = try std.fs.path.join(arena, &.{ tmp_root, "backends", "test-backend", "s-1" });
    for ([_][]const u8{ cache, library_caches, temp, session }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }

    const profile = try agent_backend_profile(arena, io, session, &.{}, home, temp);
    const real_tmp = try paths.real_path(arena, io, "/tmp");
    const has = struct {
        fn root(roots: []const []const u8, path: []const u8) bool {
            for (roots) |item| {
                if (std.mem.eql(u8, item, path)) return true;
            }
            return false;
        }
    }.root;
    try std.testing.expect(has(profile.write_roots, session));
    try std.testing.expect(has(profile.write_roots, temp));
    try std.testing.expectEqual(IS_MACOS, has(profile.write_roots, temp_parent));
    try std.testing.expect(has(profile.write_roots, real_tmp));
    try std.testing.expect(has(profile.write_roots, cache));
    try std.testing.expect(has(profile.write_roots, library_caches));
    try std.testing.expect(!has(profile.write_roots, npm));

    var sbpl: std.Io.Writer.Allocating = .init(arena);
    try seatbelt.write_profile(&sbpl.writer, &profile);
    const temp_rule = try std.fmt.allocPrint(arena, "(subpath \"{s}\")", .{temp});
    try std.testing.expect(std.mem.find(u8, sbpl.written(), temp_rule) != null);
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
test "backend_child: env filtering, private TMPDIR, and agent_backend sandbox profile" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    const worktree = try std.fs.path.join(gpa, &.{ tmp_root, "worktree" });
    defer gpa.free(worktree);
    try std.Io.Dir.cwd().createDirPath(io, worktree);

    const own_tree = try std.fs.path.join(gpa, &.{ tmp_root, "product_state" });
    defer gpa.free(own_tree);
    try std.Io.Dir.cwd().createDirPath(io, own_tree);

    const desc = test_descriptor(&.{"$HOME/product_state"});

    // Verify agent_backend_profile directly (network on, writes only in folder + sandbox_trees).
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const sess_folder = try std.fs.path.join(
            arena,
            &.{ tmp_root, "backends", "test-backend", "env-1" },
        );
        try std.Io.Dir.cwd().createDirPath(io, sess_folder);
        const profile = try agent_backend_profile(
            arena,
            io,
            sess_folder,
            desc.sandbox_trees,
            tmp_root,
            "",
        );
        try std.testing.expectEqual(Profile.NetMode.on, profile.net.effective());
        try std.testing.expect(!profile.writes_open);
        // The session folder and the shared `/tmp`: no temp given, no cache in this home.
        try std.testing.expectEqual(@as(usize, 2), profile.write_roots.len);
        try std.testing.expectEqualStrings(
            try paths.real_path(arena, io, "/tmp"),
            profile.write_roots[1],
        );
        try std.testing.expectEqual(@as(usize, 1), profile.own.len);

        var sbpl: std.Io.Writer.Allocating = .init(arena);
        try seatbelt.write_profile(&sbpl.writer, &profile);
        const sbpl_text = sbpl.written();
        try std.testing.expect(std.mem.indexOf(u8, sbpl_text, "(deny file-write*)") != null);
        try std.testing.expect(std.mem.indexOf(u8, sbpl_text, "product_state") != null);
        try std.testing.expect(std.mem.indexOf(u8, sbpl_text, worktree) == null);
        try std.testing.expect(std.mem.indexOf(u8, sbpl_text, "deny network-outbound") == null);
    }

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("KEEP_ME", "visible");
    try env.put("SECRET_KEY", "must-not-leak");
    try env.put("DROPPED_VAR", "gone");
    try env.put("DROP_PREFIX_TOKEN", "gone-prefix");
    try env.put("TMPDIR", "/inherited/should-be-dropped");
    try env.put(lifeline.OWNER_ENV, "999:1");
    try env.put("OVERRIDE_ME", "inherited");

    const detected = guard_module.detect(gpa, io, guard_module.Kind.native());
    const accepted: Capabilities = if (detected.available) .empty else .full;

    const worktree_probe = try std.fs.path.join(gpa, &.{ worktree, "denied.txt" });
    defer gpa.free(worktree_probe);
    const own_probe = try std.fs.path.join(gpa, &.{ own_tree, "allowed.txt" });
    defer gpa.free(own_probe);
    const session_probe = try std.fs.path.join(
        gpa,
        &.{ tmp_root, "backends", "test-backend", "env-run", "tmp", "ok.txt" },
    );
    defer gpa.free(session_probe);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{
            fake_exe,
            "dump_env",
            session_probe,
            own_probe,
            worktree_probe,
        },
        .cwd = worktree,
        .ymir_home = tmp_root,
        .session_id = "env-run",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &detected,
        .accepted = accepted,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    defer child.deinit();

    const expected_tmpdir = try std.fmt.allocPrint(gpa, "ENV:TMPDIR={s}", .{child.tmp_dir()});
    defer gpa.free(expected_tmpdir);

    try drive_until_done(&loop, &child, 10_000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expectEqual(@as(?u32, 0), collector.exit_info.code);

    var saw_keep = false;
    var saw_tmpdir = false;
    var saw_set = false;
    var saw_override = false;
    var probe0: []const u8 = "";
    var probe1: []const u8 = "";
    var probe2: []const u8 = "";
    for (collector.lines.items) |line| {
        if (std.mem.eql(u8, line, "ENV:KEEP_ME=visible")) saw_keep = true;
        if (std.mem.eql(u8, line, expected_tmpdir)) saw_tmpdir = true;
        if (std.mem.eql(u8, line, "ENV:BACKEND_SET=yes")) saw_set = true;
        if (std.mem.eql(u8, line, "ENV:OVERRIDE_ME=from-descriptor")) saw_override = true;
        try std.testing.expect(!std.mem.startsWith(u8, line, "ENV:SECRET_KEY="));
        try std.testing.expect(!std.mem.startsWith(u8, line, "ENV:DROPPED_VAR="));
        try std.testing.expect(!std.mem.startsWith(u8, line, "ENV:DROP_PREFIX_"));
        try std.testing.expect(!std.mem.startsWith(u8, line, "ENV:" ++ lifeline.OWNER_ENV ++ "="));
        if (std.mem.startsWith(u8, line, "PROBE_0=")) probe0 = line;
        if (std.mem.startsWith(u8, line, "PROBE_1=")) probe1 = line;
        if (std.mem.startsWith(u8, line, "PROBE_2=")) probe2 = line;
    }
    try std.testing.expect(saw_keep);
    try std.testing.expect(saw_tmpdir);
    try std.testing.expect(saw_set);
    try std.testing.expect(saw_override);
    try std.testing.expectEqualStrings("PROBE_0=ok", probe0);
    try std.testing.expectEqualStrings("PROBE_1=ok", probe1);
    if (detected.available) {
        try std.testing.expectEqualStrings("PROBE_2=denied", probe2);
    }
}

// no reference test: the model proxy profile is new (antigravity-permissions-review.md)
test "backend_child: model_proxy profile hides the project and ymir state, opens the session" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const home = try std.fs.path.join(arena, &.{ tmp_root, "home" });
    const project = try std.fs.path.join(arena, &.{ tmp_root, "project" });
    const state = try std.fs.path.join(arena, &.{ tmp_root, "state" });
    const session = try std.fs.path.join(arena, &.{ state, "backends", "test-backend", "s-1" });
    const own_tree = try std.fs.path.join(arena, &.{ home, "product_state" });
    for ([_][]const u8{ home, project, session, own_tree }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const ssh = try std.fs.path.join(arena, &.{ home, ".ssh" });

    const agent = try std.fs.path.join(arena, &.{ tmp_root, "agent.sock" });
    const own_socket = McpServer.SOCKET_FOLDER_PREFIX ++ "1-aa/server.sock";
    const profile = try model_proxy_profile(arena, io, session, &.{"~/product_state"}, home, .{
        .project = project,
        .state = state,
        .ssh_agent = agent,
        .mcp_socket = own_socket,
    });
    try std.testing.expectEqual(Profile.NetMode.on, profile.net.effective());
    try std.testing.expect(!profile.writes_open);
    try std.testing.expectEqual(@as(usize, 1), profile.write_roots.len);
    try std.testing.expectEqualStrings(session, profile.write_roots[0]);
    try std.testing.expectEqual(@as(usize, 1), profile.own.len);
    try std.testing.expect(hidden_by(profile.hide, project));
    try std.testing.expect(hidden_by(profile.hide, state));
    try std.testing.expect(hidden_by(profile.hide, ssh));
    // The fixture lies in this checkout, so its git top (which holds the home) is hidden too;
    // the own tree opens again after the hides. macOS: the login keychain file is read only.
    const reveals: usize = if (IS_MACOS) 3 else 2;
    try std.testing.expectEqual(reveals, profile.reveal.len);
    try std.testing.expectEqualStrings(session, profile.reveal[0].path);
    try std.testing.expect(profile.reveal[0].write);
    try std.testing.expectEqualStrings(own_tree, profile.reveal[1].path);
    try std.testing.expect(profile.reveal[1].write);
    if (IS_MACOS) {
        const keychain =
            try std.fs.path.join(arena, &.{ home, "Library", "Keychains", "login.keychain-db" });
        try std.testing.expectEqualStrings(keychain, profile.reveal[2].path);
        try std.testing.expect(!profile.reveal[2].write);
    }
    try std.testing.expectEqual(@as(usize, 1), profile.sockets_deny.len);
    try std.testing.expectEqualStrings(agent, profile.sockets_deny[0]);
    // Reads: only the system trees besides the session, the own trees and the reveals.
    const read_roots = profile.read_roots orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Profile.SYSTEM_READS.ptr, read_roots.ptr);
    try std.testing.expectEqual(@as(usize, 1), profile.socket_prefixes_deny.len);
    try std.testing.expectEqualStrings(
        McpServer.SOCKET_FOLDER_PREFIX,
        profile.socket_prefixes_deny[0],
    );
    try std.testing.expectEqual(@as(usize, 1), profile.sockets_allow.len);
    try std.testing.expectEqualStrings(own_socket, profile.sockets_allow[0]);

    // A session started in the home folder: the home is hidden, the own trees open again.
    const home_session = try model_proxy_profile(arena, io, session, &.{"~/product_state"}, home, .{
        .project = home,
        .state = state,
    });
    try std.testing.expect(hidden_by(home_session.hide, home));
    try std.testing.expectEqualStrings(own_tree, home_session.reveal[1].path);

    var sbpl: std.Io.Writer.Allocating = .init(arena);
    try seatbelt.write_profile(&sbpl.writer, &profile);
    const text = sbpl.written();
    const deny_at = std.mem.find(u8, text, "(deny file-read* file-write*") orelse
        return error.TestUnexpectedResult;
    const project_rule = try std.fmt.allocPrint(arena, "(subpath \"{s}\")", .{project});
    const project_at = std.mem.find(u8, text[deny_at..], project_rule);
    try std.testing.expect(project_at != null);
    const reveal_rule = try std.fmt.allocPrint(
        arena,
        "(allow file-read* file-write* (subpath \"{s}\"))\n",
        .{session},
    );
    const reveal_at = std.mem.find(u8, text, reveal_rule) orelse
        return error.TestUnexpectedResult;
    // A later seatbelt rule wins: the session folder opens again after the hides.
    try std.testing.expect(reveal_at > deny_at);
    // The network stays open: no IP deny; only the ssh agent socket is denied.
    try std.testing.expect(std.mem.find(u8, text, "(remote ip") == null);
    const agent_rule = try std.fmt.allocPrint(
        arena,
        "(deny network-outbound (literal \"{s}\"))\n",
        .{agent},
    );
    try std.testing.expect(std.mem.find(u8, text, agent_rule) != null);
    // A hidden tree also refuses a socket connect (Seatbelt checks it as network-outbound).
    const socket_rule = try std.fmt.allocPrint(arena, "(deny network-outbound (subpath \"{s}\")", .{
        project,
    });
    try std.testing.expect(std.mem.find(u8, text, socket_rule) != null);
}

// no reference test: the model proxy profile is new (AGG review note N2, zig-lang limit rule)
test "backend_child: a model proxy profile path past the ancestor limit is refused" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A path's ancestor count is its component count: the separators of an absolute path.
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(arena, tmp_root);
    while (std.mem.count(u8, deep.items, "/") < Profile.ANCESTORS_MAX) {
        try deep.appendSlice(arena, "/d");
    }
    const at_limit = try arena.dupe(u8, deep.items);
    const fits = try model_proxy_profile(arena, io, at_limit, &.{}, "", .{
        .project = "",
        .state = "",
    });
    try std.testing.expectEqualStrings(at_limit, fits.reveal[0].path);
    try deep.appendSlice(arena, "/d");
    try std.testing.expectError(
        error.PathTooDeep,
        model_proxy_profile(arena, io, deep.items, &.{}, "", .{ .project = "", .state = "" }),
    );
    // The start refuses such a session folder before any process.
    const detected = guard_module.detect(gpa, io, guard_module.Kind.native());
    // Gap, not a pass: the refusal comes after the sandbox check, which needs an OS sandbox.
    if (!detected.available) return error.SkipZigTest;
    var desc = test_descriptor(&.{});
    desc.confinement = .model_proxy;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();
    var child: BackendChild = .{};
    defer child.deinit();
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    const started = child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{"/bin/echo"},
        .cwd = tmp_root,
        .ymir_home = at_limit,
        .session_id = "deep",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &detected,
        .sandbox_enabled = false,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);
    try std.testing.expectError(error.SandboxMissing, started);
    try std.testing.expectEqualStrings("TestBackend runs only inside ymir's OS sandbox, and the " ++
        "sandbox does not work here: a path of its sandbox profile is more than 64 folders " ++
        "deep", err_msg);
    try std.testing.expectEqual(@as(u32, 0), collector.exit_count);
}

// no reference test: the model proxy profile is new (antigravity-permissions-review.md)
test "backend_child: a model proxy runs in its profile with the process sandbox off" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const detected = guard_module.detect(gpa, io, guard_module.Kind.native());
    // Gap, not a pass: this host has no OS sandbox (the refusal test covers that route).
    if (!detected.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Outside any git checkout: in this one, the hidden git top would also hide the sibling
    // and the home, and the read roots would go untested.
    var tag_bytes: [4]u8 = undefined;
    io.random(&tag_bytes);
    const temp = if (IS_MACOS) "/private/tmp" else "/tmp";
    const tmp_root = try arena.print("{s}/ymir-agg-read-{x}", .{ temp, &tag_bytes });
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch |err|
        std.log.warn("cannot remove the read probe folder: {t}", .{err});

    const home = try std.fs.path.join(arena, &.{ tmp_root, "home" });
    const project = try std.fs.path.join(arena, &.{ tmp_root, "project" });
    const state = try std.fs.path.join(arena, &.{ tmp_root, "state" });
    const own_tree = try std.fs.path.join(arena, &.{ home, "product_state" });
    for ([_][]const u8{ project, state, own_tree }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const sibling = try std.fs.path.join(arena, &.{ tmp_root, "sibling" });
    try std.Io.Dir.cwd().createDirPath(io, sibling);
    const project_secret = try std.fs.path.join(arena, &.{ project, "secret.txt" });
    const state_secret = try std.fs.path.join(arena, &.{ state, "secret.txt" });
    const own_file = try std.fs.path.join(arena, &.{ own_tree, "login.json" });
    // D1: a folder beside the project and a file in the home outside the project.
    const sibling_file = try std.fs.path.join(arena, &.{ sibling, "notes.txt" });
    const home_file = try std.fs.path.join(arena, &.{ home, "notes.txt" });
    const files = [_][]const u8{ project_secret, state_secret, own_file, sibling_file, home_file };
    for (files) |path| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "s3cret" });
    }

    var desc = test_descriptor(&.{"$HOME/product_state"});
    desc.confinement = .model_proxy;

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    // The same answers for a session in the project and one started in the home folder.
    const Case = struct { project: []const u8, session_id: []const u8 };
    const cases = [_]Case{
        .{ .project = project, .session_id = "proxy-run" },
        .{ .project = home, .session_id = "proxy-home" },
    };
    for (cases) |case| {
        var collector: TestCollector = .{ .gpa = gpa };
        defer collector.deinit();
        var child: BackendChild = .{};
        defer child.deinit();
        var err_buf: [256]u8 = undefined;
        var err_msg: []const u8 = "";
        try child.start(gpa, io, &loop, null, &desc, .{
            .argv = &.{
                fake_exe, "read_probe", files[0], files[1], files[2], files[3], files[4],
            },
            .cwd = case.project,
            .ymir_home = state,
            .session_id = case.session_id,
            .home = home,
            .runner_env = &env,
            .bridge_exe = fake_exe,
            .guard = &detected,
            // A model proxy ignores both: its profile holds with no capability accepted.
            .accepted = .full,
            .sandbox_enabled = false,
            .callbacks = collector.callbacks(),
        }, 0, &err_buf, &err_msg);

        try drive_until_done(&loop, &child, 10_000);
        try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
        try std.testing.expectEqual(@as(?u32, 0), collector.exit_info.code);
        const session = try std.fs.path.join(
            arena,
            &.{ state, "backends", "test-backend", case.session_id },
        );
        const expected_cwd = try std.fmt.allocPrint(arena, "CWD:{s}", .{session});
        const want = [_][]const u8{
            expected_cwd,    "READ_0=denied", "READ_1=denied", "READ_2=ok",
            "READ_3=denied", "READ_4=denied",
        };
        try std.testing.expectEqual(want.len, collector.lines.items.len);
        for (want, collector.lines.items) |expected, line| {
            try std.testing.expectEqualStrings(expected, line);
        }
    }
}

// no reference test: the model proxy profile is new (AGG review B1 and D2)
test "backend_child: a model proxy connects to its own MCP socket only" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const detected = guard_module.detect(gpa, io, guard_module.Kind.native());
    // Gap, not a pass: this host has no OS sandbox (the refusal test covers that route).
    if (!detected.available) return error.SkipZigTest;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A socket path has at most about 104 bytes: the fixture lives in the system temp folder,
    // and the MCP folders carry the real prefix.
    var tag_bytes: [4]u8 = undefined;
    io.random(&tag_bytes);
    const tag = try arena.print("{x}", .{&tag_bytes});
    const temp = if (IS_MACOS) "/private/tmp" else "/tmp";
    const root = try arena.print("{s}/ymir-agg-{s}", .{ temp, tag });
    const own_folder = try arena.print("{s}t{s}-own", .{ McpServer.SOCKET_FOLDER_PREFIX, tag });
    const other_folder =
        try arena.print("{s}t{s}-other", .{ McpServer.SOCKET_FOLDER_PREFIX, tag });
    const folders = [_][]const u8{ root, own_folder, other_folder };
    defer for (folders) |dir| std.Io.Dir.cwd().deleteTree(io, dir) catch |err|
        std.log.warn("cannot remove the socket probe folder: {t}", .{err});

    const home = try std.fs.path.join(arena, &.{ root, "home" });
    const project = try std.fs.path.join(arena, &.{ root, "project" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    for ([_][]const u8{ home, project, state, own_folder, other_folder }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const sockets = [_][]const u8{
        try std.fs.path.join(arena, &.{ state, "host.sock" }),
        try std.fs.path.join(arena, &.{ project, "dev.sock" }),
        try std.fs.path.join(arena, &.{ other_folder, "server.sock" }),
        try std.fs.path.join(arena, &.{ own_folder, "server.sock" }),
    };
    var listeners: [sockets.len]Fd = undefined;
    var listening: usize = 0;
    defer for (listeners[0..listening]) |fd| fd_module.close(fd);
    for (sockets, &listeners) |path, *fd| {
        fd.* = try unix_socket.listen(path);
        listening += 1;
    }

    var desc = test_descriptor(&.{});
    desc.confinement = .model_proxy;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();
    var collector: TestCollector = .{ .gpa = gpa };
    defer collector.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var child: BackendChild = .{};
    defer child.deinit();
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";
    try child.start(gpa, io, &loop, null, &desc, .{
        .argv = &.{ fake_exe, "connect_probe", sockets[0], sockets[1], sockets[2], sockets[3] },
        .cwd = project,
        .ymir_home = state,
        .session_id = "sock-run",
        .home = home,
        .runner_env = &env,
        .mcp_socket = sockets[3],
        .guard = &detected,
        .sandbox_enabled = false,
        .callbacks = collector.callbacks(),
    }, 0, &err_buf, &err_msg);

    try drive_until_done(&loop, &child, 10_000);
    try std.testing.expectEqual(@as(u32, 1), collector.exit_count);
    try std.testing.expectEqual(@as(?u32, 0), collector.exit_info.code);
    // macOS refuses the connect; on Linux the socket is not in the sandbox at all.
    const refused = if (IS_MACOS) "denied:PermissionDenied" else "denied:FileNotFound";
    const want = [_][]const u8{
        "CONNECT_0=" ++ refused, // in ymir's hidden state
        "CONNECT_1=" ++ refused, // in the hidden project
        "CONNECT_2=" ++ refused, // another session's MCP socket
        "CONNECT_3=ok", // the session's own MCP socket
    };
    try std.testing.expectEqual(want.len, collector.lines.items.len);
    for (want, collector.lines.items) |expected, line| {
        try std.testing.expectEqualStrings(expected, line);
    }
}

// no reference test: the model proxy refusal is new (antigravity-permissions-review.md)
test "backend_child: a model proxy does not start without an OS sandbox" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var desc = test_descriptor(&.{});
    desc.confinement = .model_proxy;
    const Case = struct { guard: Guard, text: []const u8 };
    const cases = [_]Case{
        .{
            .guard = passthrough_guard(),
            .text = "TestBackend runs only inside ymir's OS sandbox, and the sandbox does not " ++
                "work here: no sandbox backend was found",
        },
        .{
            .guard = .{
                .kind = .passthrough,
                .available = false,
                .why = "already inside a sandbox (its rules apply)",
            },
            .text = "TestBackend runs only inside ymir's OS sandbox, and the sandbox does not " ++
                "work here: already inside a sandbox (its rules apply)",
        },
    };
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();
    for (cases) |case| {
        var collector: TestCollector = .{ .gpa = gpa };
        defer collector.deinit();
        var child: BackendChild = .{};
        defer child.deinit();
        var err_buf: [256]u8 = undefined;
        var err_msg: []const u8 = "";
        const started = child.start(gpa, io, &loop, null, &desc, .{
            .argv = &.{"/bin/echo"},
            .cwd = tmp_root,
            .ymir_home = tmp_root,
            .session_id = "refused",
            .home = tmp_root,
            .runner_env = &env,
            .guard = &case.guard,
            .accepted = .full,
            .sandbox_enabled = false,
            .callbacks = collector.callbacks(),
        }, 0, &err_buf, &err_msg);
        try std.testing.expectError(error.SandboxMissing, started);
        try std.testing.expectEqualStrings(case.text, err_msg);
        // Refused before any effect: no session folder and no exit event.
        try std.testing.expectEqual(@as(u32, 0), collector.exit_count);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "backends", .{}));
    }
}

// no reference test: backend/child.zig is new in this repo and absent at a0301b53d
// no reference test: the model proxy profile is new (antigravity-permissions-review.md)
test "backend_child: a model proxy without its profile is refused, not spawned bare" {
    try std.testing.expectError(error.SandboxMissing, spawn_profile(.model_proxy, null));
    const profile: Profile = .{};
    try std.testing.expectEqual(
        @as(?*const Profile, &profile),
        try spawn_profile(.model_proxy, &profile),
    );
    const none = try spawn_profile(.session_switch, null);
    try std.testing.expectEqual(@as(?*const Profile, null), none);
}

test "backend_child: max_children cap refuses extra child and frees slot on exit" {
    if (IS_WINDOWS) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    var sys_clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, sys_clock.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();

    const desc = test_descriptor(&.{}); // max_children = 2
    const guard = passthrough_guard();
    var limiter: Limiter = .{};
    defer limiter.deinit(gpa);

    var c1: BackendChild = .{};
    var c2: BackendChild = .{};
    var c3: BackendChild = .{};
    defer c1.deinit();
    defer c2.deinit();
    defer c3.deinit();

    const fake_exe = try fake_backend_exe(gpa, io);
    defer gpa.free(fake_exe);
    var err_buf: [256]u8 = undefined;
    var err_msg: []const u8 = "";

    try c1.start(gpa, io, &loop, &limiter, &desc, .{
        .argv = &.{ fake_exe, "echo" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "cap-1",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
    }, 0, &err_buf, &err_msg);

    try c2.start(gpa, io, &loop, &limiter, &desc, .{
        .argv = &.{ fake_exe, "echo" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "cap-2",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
    }, TOKEN_SPAN, &err_buf, &err_msg);

    try std.testing.expectEqual(@as(u32, 2), limiter.active(desc.id));

    try std.testing.expectError(
        error.TooManyChildren,
        c3.start(gpa, io, &loop, &limiter, &desc, .{
            .argv = &.{ fake_exe, "echo" },
            .cwd = tmp_root,
            .ymir_home = tmp_root,
            .session_id = "cap-3",
            .home = tmp_root,
            .runner_env = &env,
            .guard = &guard,
            .accepted = .full,
        }, TOKEN_SPAN * 2, &err_buf, &err_msg),
    );
    try std.testing.expectEqualStrings("TestBackend: 2 sessions run already; close one", err_msg);

    // Stopping one child frees its slot so a new session can start.
    c1.stop();
    try drive_until_done(&loop, &c1, 5000);
    try std.testing.expectEqual(@as(u32, 1), limiter.active(desc.id));

    try c3.start(gpa, io, &loop, &limiter, &desc, .{
        .argv = &.{ fake_exe, "echo" },
        .cwd = tmp_root,
        .ymir_home = tmp_root,
        .session_id = "cap-3",
        .home = tmp_root,
        .runner_env = &env,
        .guard = &guard,
        .accepted = .full,
    }, TOKEN_SPAN * 2, &err_buf, &err_msg);
    try std.testing.expectEqual(@as(u32, 2), limiter.active(desc.id));

    c2.stop();
    c3.stop();
    c2.close();
    c3.close();
    try std.testing.expectEqual(@as(u32, 0), limiter.active(desc.id));
}
