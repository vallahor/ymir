//! The Linux backend: bwrap. The root is bound read-only, `/dev` and `/proc` are fresh, the
//! writable trees are bound over it, the read-only rules over those, and a hidden path gets an
//! empty tmpfs (a folder) or `/dev/null` (a file). Only paths that exist are bound: bwrap fails
//! on a missing one. A mount stays on its folder when a folder above it moves, and a mount
//! point itself cannot move, so no guard rule is needed.
//!
//! Any network mode but `on` unshares the network: the namespace has only its own loopback.
//! The proxy would come in through a Unix socket and a relay inside the namespace; the relay
//! is not built yet, so the backend does not claim `net_proxy_only` and an allowlist is closed.

const std = @import("std");
const profile_module = @import("profile.zig");
const Profile = profile_module.Profile;

pub const BWRAP = "/usr/bin/bwrap";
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

/// The argv that runs `argv` under the profile.
pub fn wrap(
    arena: std.mem.Allocator,
    probe: Probe,
    profile: *const Profile,
    argv: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, &.{ BWRAP, "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc" });
    for (profile.write_roots) |root| try bind(arena, &out, probe, "--bind", root);
    for (profile.own) |tree| try bind(arena, &out, probe, "--bind", tree);
    for (profile.write_rules) |rule| try bind(arena, &out, probe, if (rule.write) "--bind" else "--ro-bind", rule.path);
    for (profile.deny) |deny| {
        if (!deny.read) {
            try bind(arena, &out, probe, "--ro-bind", deny.path);
        } else {
            try hide(arena, &out, probe, deny.path);
        }
    }
    for (profile.hide) |item| try hide(arena, &out, probe, item.path);
    for (profile.sockets_deny) |socket| {
        try out.appendSlice(arena, &.{ "--unsetenv", "SSH_AUTH_SOCK" });
        if (probe.kind(socket) != .missing) try out.appendSlice(arena, &.{ "--ro-bind", "/dev/null", socket });
    }
    if (profile.net.effective() != .on) try out.append(arena, "--unshare-net");
    try out.appendSlice(arena, &.{ "--die-with-parent", "--" });
    try out.appendSlice(arena, argv);
    return out.items;
}

fn bind(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), probe: Probe, flag: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (probe.kind(path) == .missing) return;
    try out.appendSlice(arena, &.{ flag, path, path });
}

fn hide(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), probe: Probe, path: []const u8) error{OutOfMemory}!void {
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
            if (entry.len == path.len + 1 and std.mem.startsWith(u8, entry, path) and entry[path.len] == '/') return .folder;
        }
        return .missing;
    }
};

test "sandbox bwrap: binds in order, hidden paths, sockets and the network" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: ListProbe = .{ .entries = &.{ "/w/proj/", "/w/proj/.git/hooks/", "/w/secret/", "/w/token", "/w/agent.sock", "/w/proj/locked/" } };
    const profile: Profile = .{
        .write_roots = &.{ "/w/proj", "/missing" },
        .write_rules = &.{.{ .path = "/w/proj/.git/hooks", .write = false }},
        .hide = &.{ .{ .path = "/w/secret", .tree = true }, .{ .path = "/w/token", .tree = false } },
        .deny = &.{.{ .path = "/w/proj/locked", .read = false, .why = "r" }},
        .sockets_deny = &.{"/w/agent.sock"},
        .net = .{ .mode = .off },
    };
    const argv = try wrap(arena, list.probe(), &profile, &.{ "/bin/bash", "-s" });
    const joined = try std.mem.join(arena, " ", argv);
    try testing.expectEqualStrings(BWRAP ++ " --ro-bind / / --dev /dev --proc /proc" ++
        " --bind /w/proj /w/proj --ro-bind /w/proj/.git/hooks /w/proj/.git/hooks" ++
        " --ro-bind /w/proj/locked /w/proj/locked --tmpfs /w/secret --ro-bind /dev/null /w/token" ++
        " --unsetenv SSH_AUTH_SOCK --ro-bind /dev/null /w/agent.sock" ++
        " --unshare-net --die-with-parent -- /bin/bash -s", joined);

    const open: Profile = .{ .write_roots = &.{"/w/proj"}, .net = .{ .mode = .on } };
    const open_argv = try wrap(arena, list.probe(), &open, &.{"/bin/true"});
    const open_joined = try std.mem.join(arena, " ", open_argv);
    try testing.expect(std.mem.find(u8, open_joined, "--unshare-net") == null);
}
