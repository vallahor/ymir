//! When the main session takes file undo snapshots. Before the first batch of a turn that may
//! write, and after each such batch, the work tree goes into the project's snapshot store under
//! `<root>/.ymir/local/snapshots`. These are the three conditions: which batch may write, which
//! agent takes snapshots, and which folder is the root of the store.

const std = @import("std");
const assert = std.debug.assert;
const tools = @import("tools.zig");
const catalog = @import("../harness/catalog.zig");
const paths = @import("../platform/paths.zig");

/// A batch with a call that may change files: a catalog tool outside the read lane (write,
/// edit, bash), or `codemode`. Another tool outside the catalog (an MCP tool) does not count.
pub fn snap_writes(calls: []const tools.Call) bool {
    for (calls) |call| {
        if (std.mem.eql(u8, call.name, "codemode")) return true;
        const kind = catalog.kind_of(call.name) orelse continue;
        if (catalog.lane_of(kind) != .read) return true;
    }
    return false;
}

/// What decides whether an agent takes snapshots.
pub const Agent = struct {
    /// A worker works in its own worktree.
    worker: bool,
    oracle: bool,
    /// The working folder.
    cwd: []const u8,
    /// The value of `HOME`; null: not set.
    home: ?[]const u8,
    /// The value of `YMIR_SNAPSHOTS`; null: not set.
    snapshots: ?[]const u8,
};

/// Snapshots for this agent: not a worker and not an oracle, a working folder that is not empty,
/// `/` or `$HOME`, and `YMIR_SNAPSHOTS` is not `0`.
pub fn snap_wanted(agent: Agent) bool {
    if (agent.worker or agent.oracle) return false;
    if (agent.cwd.len == 0 or std.mem.eql(u8, agent.cwd, "/")) return false;
    if (agent.home) |home| {
        if (std.mem.eql(u8, agent.cwd, home)) return false;
    }
    const snapshots = agent.snapshots orelse return true;
    return !std.mem.eql(u8, snapshots, "0");
}

/// The root of the snapshot store: the git root above the working folder `cwd` (absolute, normal
/// form), else `cwd` itself. So a package folder inside a repository gets no `.ymir` of its own.
pub fn snap_root(gpa: std.mem.Allocator, os: paths.Os, cwd: []const u8, probe: paths.Probe) paths.Error![]u8 {
    assert(cwd.len > 0);
    return paths.project_root(gpa, os, cwd, probe);
}

const testing = std.testing;

fn calls_of(comptime names: []const []const u8) [names.len]tools.Call {
    var calls: [names.len]tools.Call = undefined;
    for (names, &calls) |name, *call| call.* = .{ .id = "c", .name = name, .args_json = "{}" };
    return calls;
}

test "file undo: snap_writes is true for write, edit, bash and codemode" {
    inline for (.{ "write", "edit", "bash", "codemode" }) |name| {
        const calls = comptime calls_of(&.{name});
        try testing.expect(snap_writes(&calls));
    }
    // One writing call among reads is enough.
    const mixed = comptime calls_of(&.{ "read", "grep", "edit", "ls" });
    try testing.expect(snap_writes(&mixed));
}

test "file undo: snap_writes is false for reads, other tools and an empty batch" {
    const reads = comptime calls_of(&.{ "read", "grep", "find", "ls" });
    try testing.expect(!snap_writes(&reads));
    const other = comptime calls_of(&.{ "mcp__server__tool", "scout" });
    try testing.expect(!snap_writes(&other));
    try testing.expect(!snap_writes(&.{}));
}

const MAIN: Agent = .{ .worker = false, .oracle = false, .cwd = "/code/repo", .home = "/home/u", .snapshots = null };

test "file undo: snap_wanted for the main session in a project folder" {
    try testing.expect(snap_wanted(MAIN));
    var agent = MAIN;
    agent.home = null;
    try testing.expect(snap_wanted(agent));
    agent.snapshots = "1";
    try testing.expect(snap_wanted(agent));
}

test "file undo: snap_wanted is false for a worker and an oracle" {
    var agent = MAIN;
    agent.worker = true;
    try testing.expect(!snap_wanted(agent));
    agent = MAIN;
    agent.oracle = true;
    try testing.expect(!snap_wanted(agent));
}

test "file undo: snap_wanted is false for an empty working folder, / and $HOME" {
    var agent = MAIN;
    agent.cwd = "";
    try testing.expect(!snap_wanted(agent));
    agent.cwd = "/";
    try testing.expect(!snap_wanted(agent));
    agent.cwd = "/home/u";
    try testing.expect(!snap_wanted(agent));
}

test "file undo: snap_wanted is false with YMIR_SNAPSHOTS=0" {
    var agent = MAIN;
    agent.snapshots = "0";
    try testing.expect(!snap_wanted(agent));
}

/// A probe over a fixed list of paths.
const ListProbe = struct {
    entries: []const []const u8,

    fn probe(list: *const ListProbe) paths.Probe {
        return .{ .context = list, .exists_fn = exists };
    }

    fn exists(context: *const anyopaque, path: []const u8) bool {
        const list: *const ListProbe = @ptrCast(@alignCast(context));
        for (list.entries) |entry| {
            if (std.mem.eql(u8, entry, path)) return true;
        }
        return false;
    }
};

test "file undo: snap_root is the git root above the working folder" {
    const list: ListProbe = .{ .entries = &.{"/code/repo/.git"} };
    const nested = try snap_root(testing.allocator, .linux, "/code/repo/pkg/sub", list.probe());
    defer testing.allocator.free(nested);
    try testing.expectEqualStrings("/code/repo", nested);
    const same = try snap_root(testing.allocator, .linux, "/code/repo", list.probe());
    defer testing.allocator.free(same);
    try testing.expectEqualStrings("/code/repo", same);
}

test "file undo: snap_root is the working folder without a git root" {
    const list: ListProbe = .{ .entries = &.{"/other/.git"} };
    const root = try snap_root(testing.allocator, .linux, "/code/plain", list.probe());
    defer testing.allocator.free(root);
    try testing.expectEqualStrings("/code/plain", root);
}
