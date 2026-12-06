//! The Linux backend: bwrap. The root is bound read-only, `/dev` and `/proc` are fresh, the
//! writable trees are bound over it, the read-only rules over those, and a hidden path gets an
//! empty tmpfs (a folder) or `/dev/null` (a file). Only paths that exist are bound: bwrap fails
//! on a missing one. A mount stays on its folder when a folder above it moves, and a mount
//! point itself cannot move, so no guard rule is needed.
//!
//! Any network mode but `on` unshares the network: the namespace has only its own loopback.
//! For an allowlist the proxy comes in through its Unix socket, bound at the same path, and
//! the command runs under `ymir-server net-relay`, which relays the proxy's two ports on the
//! namespace loopback to that socket. The read-only root bind makes the server binary
//! readable inside. Without the relay or the socket an allowlist is closed.

const std = @import("std");
const assert = std.debug.assert;
const profile_module = @import("profile.zig");
const Profile = profile_module;

pub const BWRAP = "/usr/bin/bwrap";
/// The start of every wrapped argv: the read-only root, a fresh `/dev` and a fresh `/proc`.
const BASE = [_][]const u8{ BWRAP, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc" };
/// The argv of the detection probe: the base and the namespaces of every wrap. bwrap can be
/// present and still fail here: user namespaces off, or a `/proc` that cannot be mounted (a
/// container that masks parts of its own `/proc`).
pub const PROBE_ARGV = BASE ++ [_][]const u8{
    "--unshare-net", "--unshare-pid", "--die-with-parent", "--", "/bin/true",
};
/// The text a write under a read-only bind gives.
pub const REFUSED = "Read-only file system";

/// Answers whether a path exists, and whether it is a folder; a seam so the argv can be
/// built and tested on any system.
pub const Probe = struct {
    context: *anyopaque,
    kind_fn: *const fn (context: *anyopaque, path: []const u8) Kind,

    pub const Kind = enum { missing, file, folder };

    pub fn kind(probe: Probe, path: []const u8) Kind {
        return probe.kind_fn(probe.context, path);
    }
};

/// The file system probe of the running system.
pub const SystemProbe = struct {
    io: std.Io,

    pub fn probe(self: *SystemProbe) Probe {
        return .{ .context = self, .kind_fn = kind_of };
    }

    fn kind_of(context: *anyopaque, path: []const u8) Probe.Kind {
        const self: *SystemProbe = @ptrCast(@alignCast(context));
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return .missing;
        return if (stat.kind == .directory) .folder else .file;
    }
};

/// True when an allowlist profile can reach the proxy: the relay binary (`relay_exe`, the
/// ymir-server binary; empty: none) and the proxy's socket exist.
pub fn relay_ready(probe: Probe, profile: *const Profile, relay_exe: []const u8) bool {
    if (relay_exe.len == 0) return false;
    if (profile.net.socket.len == 0) return false;
    return probe.kind(profile.net.socket) != .missing;
}

/// The argv that runs `argv` under the profile; an allowlist with a ready relay runs it under
/// `net-relay`.
pub fn wrap(
    arena: std.mem.Allocator,
    probe: Probe,
    profile: *const Profile,
    argv: []const []const u8,
    relay_exe: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (profile.read_roots) |roots| {
        // Reads only in the listed trees: they replace the root bind; the write roots, own
        // trees and reveals are bound below.
        try out.append(arena, BWRAP);
        for (roots) |root| try bind(arena, &out, probe, "--ro-bind", root);
        try out.appendSlice(arena, BASE[4..]);
    } else {
        try out.appendSlice(arena, &BASE);
        // Open writes: the root is bound read-write; the read-only rules below still hold.
        if (profile.writes_open) out.items[1] = "--bind";
    }
    for (profile.write_roots) |root| try bind(arena, &out, probe, "--bind", root);
    for (profile.own) |tree| try bind(arena, &out, probe, "--bind", tree);
    for (profile.mount_guards) |rule|
        try bind(arena, &out, probe, if (rule.write) "--bind" else "--ro-bind", rule.path);
    for (profile.write_rules) |rule| {
        if (!rule.write and rule.lock_missing and probe.kind(rule.path) == .missing) {
            if (std.fs.path.dirname(rule.path)) |parent| {
                if (probe.kind(parent) == .folder) {
                    try out.appendSlice(arena, &.{ "--ro-bind", "/dev/null", rule.path });
                }
            }
            continue;
        }
        try bind(arena, &out, probe, if (rule.write) "--bind" else "--ro-bind", rule.path);
    }
    for (profile.deny) |deny| {
        if (!deny.read) {
            try bind(arena, &out, probe, "--ro-bind", deny.path);
        } else {
            try hide(arena, &out, probe, deny.path);
        }
    }
    for (profile.hide) |item| try hide(arena, &out, probe, item.path);
    // When root is bound read-only (`read_roots == null`), hide each denied socket prefix's parent
    // folder with an empty tmpfs so host sockets matching the prefix are absent; `reveal` and
    // `sockets_allow` below re-bind any allowed paths inside it.
    if (profile.read_roots == null) {
        for (profile.socket_prefixes_deny, 0..) |prefix, idx| {
            const dir = prefix_parent(prefix);
            if (hidden_in(profile.hide, dir)) continue;
            if (prefix_parent_seen(profile.socket_prefixes_deny[0..idx], dir)) continue;
            try hide(arena, &out, probe, dir);
        }
    }
    // After the hides: a bind inside a hidden folder's tmpfs shows the path again.
    for (profile.reveal) |item|
        try bind(arena, &out, probe, if (item.write) "--bind" else "--ro-bind", item.path);
    for (profile.sockets_deny) |socket| {
        try out.appendSlice(arena, &.{ "--unsetenv", "SSH_AUTH_SOCK" });
        if (probe.kind(socket) != .missing)
            try out.appendSlice(arena, &.{ "--ro-bind", "/dev/null", socket });
    }
    for (profile.sockets_allow) |socket| try bind(arena, &out, probe, "--bind", socket);
    if (profile.net.effective() != .on) try out.append(arena, "--unshare-net");
    const relay = profile.net.effective() == .allowlist and relay_ready(probe, profile, relay_exe);
    const socket = profile.net.socket;
    if (relay) try out.appendSlice(arena, &.{ "--bind", socket, socket });
    // When the sandbox ends, its PID namespace also ends jobs in other process groups.
    try out.appendSlice(arena, &.{ "--unshare-pid", "--die-with-parent", "--" });
    if (relay) {
        const ports = try arena.print(
            "{d},{d}",
            .{ profile.net.http_port, profile.net.socks_port },
        );
        try out.appendSlice(
            arena,
            &.{ relay_exe, "net-relay", "--socket", socket, "--listen", ports, "--" },
        );
    }
    try out.appendSlice(arena, argv);
    return out.items;
}

fn bind(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    probe: Probe,
    flag: []const u8,
    path: []const u8,
) error{OutOfMemory}!void {
    if (probe.kind(path) == .missing) return;
    try out.appendSlice(arena, &.{ flag, path, path });
}

fn prefix_parent(prefix: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, prefix, '/') orelse unreachable;
    assert(slash > 0);
    return prefix[0..slash];
}

fn hidden_in(hides: []const Profile.Hide, path: []const u8) bool {
    for (hides) |item| {
        if (item.tree and Profile.in_tree(path, item.path)) return true;
        if (!item.tree and std.mem.eql(u8, path, item.path)) return true;
    }
    return false;
}

fn prefix_parent_seen(prior: []const []const u8, dir: []const u8) bool {
    for (prior) |other| {
        if (std.mem.eql(u8, prefix_parent(other), dir)) return true;
    }
    return false;
}

fn hide(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    probe: Probe,
    path: []const u8,
) error{OutOfMemory}!void {
    switch (probe.kind(path)) {
        .missing => {},
        .folder => try out.appendSlice(arena, &.{ "--tmpfs", path }),
        .file => try out.appendSlice(arena, &.{ "--ro-bind", "/dev/null", path }),
    }
}

const testing = std.testing;

/// A probe over a fixed list: folders end with `/`.
const ListProbe = struct {
    entries: []const []const u8,

    fn probe(self: *ListProbe) Probe {
        return .{ .context = self, .kind_fn = kind_of };
    }

    fn kind_of(context: *anyopaque, path: []const u8) Probe.Kind {
        const self: *ListProbe = @ptrCast(@alignCast(context));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry, path)) return .file;
            if (entry.len == path.len + 1 and std.mem.startsWith(u8, entry, path) and
                entry[path.len] == '/') return .folder;
        }
        return .missing;
    }
};

test "sandbox bwrap: binds in order, hidden paths, sockets and the network" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{
        "/w/proj/",
        "/w/proj/.git/hooks/",
        "/w/secret/",
        "/w/token",
        "/w/agent.sock",
        "/w/proj/locked/",
    } };
    const profile: Profile = .{
        .write_roots = &.{ "/w/proj", "/missing" },
        .write_rules = &.{.{ .path = "/w/proj/.git/hooks", .write = false }},
        .hide = &.{
            .{ .path = "/w/secret", .tree = true },
            .{ .path = "/w/token", .tree = false },
        },
        .deny = &.{.{ .path = "/w/proj/locked", .read = false, .why = "r" }},
        .sockets_deny = &.{"/w/agent.sock"},
        .net = .{ .mode = .off },
    };
    const argv = try wrap(
        arena,
        list.probe(),
        &profile,
        &.{ "/bin/bash", "-s" },
        "/srv/ymir-server",
    );
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++ " --ro-bind / / --dev /dev --proc /proc" ++
        " --bind /w/proj /w/proj --ro-bind /w/proj/.git/hooks /w/proj/.git/hooks" ++
        " --ro-bind /w/proj/locked /w/proj/locked --tmpfs /w/secret --ro-bind /dev/null /w/token" ++
        " --unsetenv SSH_AUTH_SOCK --ro-bind /dev/null /w/agent.sock" ++
        " --unshare-net --unshare-pid --die-with-parent -- /bin/bash -s", joined);

    const open: Profile = .{ .write_roots = &.{"/w/proj"}, .net = .{ .mode = .on } };
    const open_argv = try wrap(arena, list.probe(), &open, &.{"/bin/true"}, "/srv/ymir-server");
    const open_joined = try std.mem.join(arena, " ", open_argv);
    try testing.expect(std.mem.find(u8, open_joined, "--unshare-net") == null);
}

// no reference test: `git grep -n -i "sandbox_level\|writes_open" a0301b53d` finds nothing; the
// expected argv is the open level of the design (yw_51781fd2610c5531/design.md, 4.1 and 4.6).
test "sandbox bwrap: open writes bind the root read-write and the floor read-only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{ "/w/proj/", "/h/.zshrc", "/h/.ssh/" } };
    const profile: Profile = .{
        .writes_open = true,
        .write_roots = &.{"/w/proj"},
        .deny = &.{.{ .path = "/h/.zshrc", .read = false, .why = "r" }},
        .hide = &.{.{ .path = "/h/.ssh", .tree = true }},
        .net = .{ .mode = .on },
    };
    const argv = try wrap(arena, list.probe(), &profile, &.{"/bin/true"}, "");
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++ " --bind / / --dev /dev --proc /proc" ++
        " --bind /w/proj /w/proj --ro-bind /h/.zshrc /h/.zshrc --tmpfs /h/.ssh" ++
        " --unshare-pid --die-with-parent -- /bin/true", joined);
}

test "sandbox bwrap: library roots protection pins parents before read-only files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{ "/w/", "/w/.ymir/", "/w/config.json" } };
    const profile: Profile = .{
        .write_roots = &.{"/w"},
        .mount_guards = &.{.{ .path = "/w/.ymir", .write = false }},
        .write_rules = &.{.{ .path = "/w/config.json", .write = false }},
        .net = .{ .mode = .off },
    };
    const argv = try wrap(arena, list.probe(), &profile, &.{"/bin/true"}, "");
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++ " --ro-bind / / --dev /dev --proc /proc" ++
        " --bind /w /w --ro-bind /w/.ymir /w/.ymir --ro-bind /w/config.json /w/config.json" ++
        " --unshare-net --unshare-pid --die-with-parent -- /bin/true", joined);
}

// no reference test: the model proxy profile is new (antigravity-permissions-review.md, D1 and
// D2 of the AGG review)
test "sandbox bwrap: read roots replace the root bind, reveals follow the hides" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{
        "/usr/",      "/s/",          "/s/session/", "/h/.agy/", "/b/exe",
        "/tmp/m/own", "/tmp/m/other",
    } };
    const profile: Profile = .{
        .write_roots = &.{"/s/session"},
        .own = &.{"/h/.agy"},
        .read_roots = &.{ "/usr", "/lib32" },
        .hide = &.{.{ .path = "/s", .tree = true }},
        .reveal = &.{
            .{ .path = "/s/session", .write = true },
            .{ .path = "/b/exe", .write = false },
        },
        .socket_prefixes_deny = &.{"/tmp/m/"},
        .sockets_allow = &.{"/tmp/m/own"},
        .net = .{ .mode = .on },
    };
    const argv = try wrap(arena, list.probe(), &profile, &.{"/bin/true"}, "");
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++ " --ro-bind /usr /usr --dev /dev --proc /proc" ++
        " --bind /s/session /s/session --bind /h/.agy /h/.agy --tmpfs /s" ++
        " --bind /s/session /s/session --ro-bind /b/exe /b/exe --bind /tmp/m/own /tmp/m/own" ++
        " --unshare-pid --die-with-parent -- /bin/true", joined);
}

test "sandbox bwrap: socket prefixes with open reads hide the parent folder before reveals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{
        "/tmp/",
        "/tmp/priv-tmp/",
        "/tmp/ymir-mcp-1/server.sock",
        "/tmp/ymir-mcp-2/server.sock",
    } };
    const profile: Profile = .{
        .write_roots = &.{"/tmp/priv-tmp"},
        .reveal = &.{.{ .path = "/tmp/priv-tmp", .write = true }},
        .socket_prefixes_deny = &.{ "/tmp/ymir-mcp-", "/tmp/other-" },
        .sockets_allow = &.{"/tmp/ymir-mcp-1/server.sock"},
        .net = .{ .mode = .on },
    };
    const argv = try wrap(arena, list.probe(), &profile, &.{"/bin/true"}, "");
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++ " --ro-bind / / --dev /dev --proc /proc" ++
        " --bind /tmp/priv-tmp /tmp/priv-tmp --tmpfs /tmp" ++
        " --bind /tmp/priv-tmp /tmp/priv-tmp" ++
        " --bind /tmp/ymir-mcp-1/server.sock /tmp/ymir-mcp-1/server.sock" ++
        " --unshare-pid --die-with-parent -- /bin/true", joined);
}

test "sandbox bwrap: missing roots entries leave the project .ymir folder writable" {
    // skip: requires POSIX (not supported on Windows).
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "project/.ymir/local");
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project = try std.fs.path.join(arena, &.{ base, "project" });
    const ymir = try std.fs.path.join(arena, &.{ project, ".ymir" });
    const profile = try Profile.build(arena, io, .{
        .write = &.{project},
        .read_only_files = &.{
            try std.fs.path.join(arena, &.{ ymir, "roots.json" }),
            try std.fs.path.join(arena, &.{ ymir, "roots.d" }),
        },
    });
    var system: SystemProbe = .{ .io = io };
    const argv = try wrap(arena, system.probe(), &profile, &.{"/bin/true"}, "");
    var project_bound = false;
    for (argv[0 .. argv.len - 1], argv[1..]) |flag, path| {
        if (std.mem.eql(u8, flag, "--ro-bind")) {
            try testing.expect(!std.mem.eql(u8, path, ymir));
            try testing.expect(!std.mem.eql(u8, path, project));
        }
        if (std.mem.eql(u8, flag, "--bind") and std.mem.eql(u8, path, project))
            project_bound = true;
    }
    try testing.expect(project_bound);
}

test "sandbox bwrap: library roots protection leaves files readable and unchanged" {
    // skip: Linux-only test.
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const guard = @import("guard.zig");
    const Child = @import("../process/root.zig").Child;
    const SystemClock = @import("../clock.zig").SystemClock;
    const gpa = testing.allocator;
    const io = testing.io;
    var system_clock: SystemClock = .init(io);
    const clock = system_clock.clock();
    const timeout_ns = 20 * std.time.ns_per_s;
    const env: []const []const u8 = &.{ "PATH=/usr/bin:/bin", "LC_ALL=C" };
    var linux = guard.detect(gpa, io, .bwrap);
    // skip: Linux bwrap sandbox unavailable in this environment.
    if (!linux.available) return error.SkipZigTest;

    // Detection checks the binary. Probe namespace access before testing the profile.
    var probe = try Child.run(gpa, io, clock, .{
        .argv = &.{
            BWRAP,           "--ro-bind", "/",         "/", "--unshare-net",
            "--unshare-pid", "--",        "/bin/true",
        },
        .env = env,
    }, timeout_ns);
    defer probe.deinit(gpa);
    if (std.mem.startsWith(u8, probe.stderr, "bwrap: No permissions to create a new namespace"))
        // skip: bwrap user namespaces not permitted in this environment.
        return error.SkipZigTest;
    const namespace_denied = "bwrap: Creating new namespace failed: Operation not permitted";
    // skip: bwrap user namespaces not permitted in this environment.
    if (std.mem.startsWith(u8, probe.stderr, namespace_denied)) return error.SkipZigTest;
    try testing.expect(probe.end.success());

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project_file = "project/.ymir/roots.json";
    const user_file = "home/.ymir/roots.json";
    try tmp.dir.createDirPath(io, "project/.ymir");
    try tmp.dir.createDirPath(io, "home/.ymir");
    try tmp.dir.writeFile(io, .{ .sub_path = project_file, .data = "project\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = user_file, .data = "user\n" });
    const profile = try profile_module.build(arena, io, .{
        .write = &.{base},
        .home = try std.fs.path.join(arena, &.{ base, "home" }),
        .read_only_files = &.{
            try std.fs.path.join(arena, &.{ base, project_file }),
            try std.fs.path.join(arena, &.{ base, user_file }),
        },
        .net = .{ .mode = .off },
    });
    var system_probe: SystemProbe = .{ .io = io };
    linux.probe = system_probe.probe();
    var missing: guard.Capabilities = .empty;
    const cases = [_]struct { script: []const u8, refusal: ?[]const u8 = null }{
        .{ .script = "touch project/.ymir/ordinary && cat " ++ project_file ++ " " ++ user_file },
        .{ .script = "printf changed > " ++ project_file, .refusal = REFUSED },
        .{ .script = "printf changed > " ++ user_file, .refusal = REFUSED },
        .{
            .script = "mv -T -- project/.ymir project/.ymir-moved",
            .refusal = "Device or resource busy",
        },
    };
    for (cases) |case| {
        var output = try guard.run(gpa, io, clock, &linux, .{
            .profile = &profile,
            .options = .{ .argv = &.{ "/bin/bash", "-c", case.script }, .env = env, .cwd = base },
        }, timeout_ns, &missing);
        defer output.deinit(gpa);
        if (case.refusal) |marker| {
            try testing.expect(!output.end.success());
            try testing.expect(std.mem.find(u8, output.stderr, marker) != null);
        } else {
            try testing.expect(output.end.success());
            try testing.expectEqualStrings("project\nuser\n", output.stdout);
        }
    }
    const project_bytes = try tmp.dir.readFileAlloc(io, project_file, arena, .limited(64));
    const user_bytes = try tmp.dir.readFileAlloc(io, user_file, arena, .limited(64));
    try testing.expectEqualStrings("project\n", project_bytes);
    try testing.expectEqualStrings("user\n", user_bytes);
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, "project/.ymir-moved", .{}),
    );
}

test "sandbox bwrap: an allowlist binds the proxy socket and runs the shell under net-relay" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{ "/w/proj/", "/run/ymir/p.sock" } };
    const profile: Profile = .{
        .write_roots = &.{"/w/proj"},
        .net = .{
            .mode = .allowlist,
            .http_port = 4100,
            .socks_port = 4101,
            .token = "t",
            .socket = "/run/ymir/p.sock",
        },
    };
    try testing.expect(relay_ready(list.probe(), &profile, "/srv/ymir-server"));
    const argv = try wrap(
        arena,
        list.probe(),
        &profile,
        &.{ "/bin/bash", "-s" },
        "/srv/ymir-server",
    );
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++
        " --ro-bind / / --dev /dev --proc /proc --bind /w/proj /w/proj" ++
        " --unshare-net --bind /run/ymir/p.sock /run/ymir/p.sock" ++
        " --unshare-pid --die-with-parent --" ++
        " /srv/ymir-server net-relay --socket /run/ymir/p.sock --listen 4100,4101 -- /bin/bash " ++
        "-s", joined);

    // No relay binary, or no socket: the namespace keeps only its loopback.
    try testing.expect(!relay_ready(list.probe(), &profile, ""));
    const closed = try std.mem.join(
        arena,
        " ",
        try wrap(arena, list.probe(), &profile, &.{"/bin/true"}, ""),
    );
    try testing.expect(std.mem.find(u8, closed, "net-relay") == null);
    try testing.expect(std.mem.find(u8, closed, "--unshare-net") != null);
    var gone = profile;
    gone.net.socket = "/run/ymir/gone.sock";
    try testing.expect(!relay_ready(list.probe(), &gone, "/srv/ymir-server"));
}

test "sandbox bwrap: missing locked run files get read-only /dev/null binds" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const main = try std.fs.path.join(arena, &.{ base, "main" });
    const wt = try std.fs.path.join(arena, &.{ main, ".ymir/local/worktrees/yw_own" });
    const scratch = try std.fs.path.join(arena, &.{ main, ".ymir/local/tmp/yw_own" });
    const own_run = try std.fs.path.join(arena, &.{ main, ".ymir/local/runs/yw_own" });
    try tmp.dir.createDirPath(io, "main/.git/worktrees/yw_own");
    try tmp.dir.createDirPath(io, "main/.ymir/local/worktrees/yw_own");
    try tmp.dir.createDirPath(io, "main/.ymir/local/tmp/yw_own");
    try tmp.dir.createDirPath(io, "main/.ymir/local/runs/yw_own");
    try tmp.dir.writeFile(io, .{
        .sub_path = "main/.ymir/local/worktrees/yw_own/.git",
        .data = try arena.print("gitdir: {s}/.git/worktrees/yw_own\n", .{main}),
    });
    const trees = try Profile.session_trees(arena, io, wt, scratch, own_run);
    const profile = try Profile.build(arena, io, .{ .write = trees.write, .rules = trees.rules });

    const own_run_dir = try std.mem.concat(arena, u8, &.{ own_run, "/" });
    const existing_db = try std.fs.path.join(arena, &.{ own_run, "session.db" });
    var list: ListProbe = .{ .entries = &.{ own_run_dir, existing_db } };
    const argv = try wrap(arena, list.probe(), &profile, &.{"/bin/true"}, "");
    const joined = try std.mem.join(arena, " ", argv);

    const bind_run = try arena.print("--bind {s} {s}", .{ own_run, own_run });
    try testing.expect(std.mem.find(u8, joined, bind_run) != null);
    const ro_db = try arena.print("--ro-bind {s} {s}", .{ existing_db, existing_db });
    try testing.expect(std.mem.find(u8, joined, ro_db) != null);

    for ([_][]const u8{
        "settings.json",
        "claude-settings.json",
        "session.db-wal",
        "session.db-shm",
        "session.db-journal",
        "session.db.writer-lock",
    }) |name| {
        const locked = try std.fs.path.join(arena, &.{ own_run, name });
        const expected = try arena.print("--ro-bind /dev/null {s}", .{locked});
        try testing.expect(std.mem.find(u8, joined, expected) != null);
    }
}
