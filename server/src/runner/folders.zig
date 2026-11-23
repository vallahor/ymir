//! The working folder and the project root of a session. The launch folder is the folder where
//! ymir was started, or the path given on the command line. The project root is the first folder
//! at or above the launch folder that holds a `.git` entry (a folder, or the file of a git
//! worktree); with none up to the volume root, the launch folder itself. The `session_start`
//! setting chooses where a new session works: `launch_folder` (the default) or `git_root`.

const Folders = @This();

const std = @import("std");
const paths = @import("../platform/paths.zig");

launch: []u8,
root: []u8,
work: []u8,

pub const SessionStart = enum {
    launch_folder,
    git_root,

    /// The value of a `session_start` setting (compact JSON text); the default for any other.
    pub fn of(text: ?[]const u8) SessionStart {
        const value = text orelse return .launch_folder;
        if (std.mem.eql(u8, value, "\"git_root\"")) return .git_root;
        return .launch_folder;
    }
};

pub fn deinit(folders: *Folders, gpa: std.mem.Allocator) void {
    gpa.free(folders.launch);
    gpa.free(folders.root);
    gpa.free(folders.work);
    folders.* = undefined;
}

/// The folders of a new session. `given` is the path from the command line (relative to
/// `current`) or null; `current` is the process's absolute working folder.
pub fn resolve(
    gpa: std.mem.Allocator,
    os: paths.Os,
    current: []const u8,
    given: ?[]const u8,
    probe: paths.Probe,
    start: SessionStart,
) paths.Error!Folders {
    const launch = if (given) |path|
        try paths.absolute(gpa, os, current, path)
    else
        try paths.normalize(gpa, os, current);
    errdefer gpa.free(launch);
    const root = try paths.project_root(gpa, os, launch, probe);
    errdefer gpa.free(root);
    const work = try gpa.dupe(u8, if (start == .git_root) root else launch);
    return .{ .launch = launch, .root = root, .work = work };
}

const testing = std.testing;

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

fn expect_folders(
    probe: paths.Probe,
    current: []const u8,
    given: ?[]const u8,
    start: SessionStart,
    root: []const u8,
    work: []const u8,
) !void {
    var folders = try resolve(testing.allocator, .linux, current, given, probe, start);
    defer folders.deinit(testing.allocator);
    try testing.expectEqualStrings(root, folders.root);
    try testing.expectEqualStrings(work, folders.work);
}

test "runner folders: a nested launch folder in a git repository, each session_start value" {
    const list: ListProbe = .{ .entries = &.{"/code/repo/.git"} };
    try expect_folders(
        list.probe(),
        "/code/repo/src/deep",
        null,
        .launch_folder,
        "/code/repo",
        "/code/repo/src/deep",
    );
    try expect_folders(
        list.probe(),
        "/code/repo/src/deep",
        null,
        .git_root,
        "/code/repo",
        "/code/repo",
    );
}

test "runner folders: a git worktree has a .git file" {
    // The probe sees an entry; a worktree's `.git` is a file, a repository's a folder.
    const list: ListProbe = .{ .entries = &.{
        "/code/repo/.git",
        "/code/repo/.ymir/local/worktrees/w1/.git",
    } };
    try expect_folders(
        list.probe(),
        "/code/repo/.ymir/local/worktrees/w1/server",
        null,
        .git_root,
        "/code/repo/.ymir/local/worktrees/w1",
        "/code/repo/.ymir/local/worktrees/w1",
    );
    try expect_folders(
        list.probe(),
        "/code/repo/.ymir/local/worktrees/w1/server",
        null,
        .launch_folder,
        "/code/repo/.ymir/local/worktrees/w1",
        "/code/repo/.ymir/local/worktrees/w1/server",
    );
}

test "runner folders: no git up to the volume root" {
    const list: ListProbe = .{ .entries = &.{} };
    try expect_folders(
        list.probe(),
        "/tmp/notes",
        null,
        .launch_folder,
        "/tmp/notes",
        "/tmp/notes",
    );
    try expect_folders(list.probe(), "/tmp/notes", null, .git_root, "/tmp/notes", "/tmp/notes");
}

test "runner folders: a launch folder given as a path" {
    const list: ListProbe = .{ .entries = &.{"/code/repo/.git"} };
    try expect_folders(
        list.probe(),
        "/home/ana",
        "/code/repo/docs",
        .launch_folder,
        "/code/repo",
        "/code/repo/docs",
    );
    try expect_folders(
        list.probe(),
        "/code/repo",
        "docs/api",
        .launch_folder,
        "/code/repo",
        "/code/repo/docs/api",
    );
    try expect_folders(
        list.probe(),
        "/code/repo",
        "docs/api",
        .git_root,
        "/code/repo",
        "/code/repo",
    );
}

test "runner folders: the session_start setting text" {
    try testing.expectEqual(SessionStart.launch_folder, SessionStart.of(null));
    try testing.expectEqual(SessionStart.launch_folder, SessionStart.of("\"launch_folder\""));
    try testing.expectEqual(SessionStart.git_root, SessionStart.of("\"git_root\""));
}
