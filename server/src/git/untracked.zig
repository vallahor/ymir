//! Untracked files as added patches for `vcs/diff`: `git diff-index` and `git diff-files` list
//! only tracked files, so a new file the agent or the user made would not show.
//! The limits and the skips follow a0301b53d:src/git/info.odin:156-163,300-360: a regular file
//! only (a symlink is not followed, so no file outside the tree is read), at most 256 KiB, no
//! NUL in the first 8 KiB (git's own binary test).

const std = @import("std");
const diff_meta = @import("diff_meta.zig");
const protocol = @import("../wire/protocol.zig");

/// An untracked file bigger than this is not shown.
pub const FILE_BYTES_MAX = 256 * 1024;
/// Untracked files looked at; the rest are left out.
pub const FILES_MAX = 5000;
/// A NUL in a file's first bytes makes it binary.
const BINARY_PROBE = 8 * 1024;

pub const Error = std.mem.Allocator.Error;

/// Appends one added-file patch per readable text file of `names` (NUL-separated paths of
/// `git ls-files --others -z`, relative to `dir`) to `out` while `out` stays within
/// `bytes_max`. Readable text files past `bytes_max` go into `omitted` (up to `omitted_max`)
/// and return true (`truncated`). A name that git would quote is left out.
pub fn append_patches(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: []const u8,
    names: []const u8,
    out: *std.ArrayList(u8),
    bytes_max: usize,
    omitted: *std.ArrayList(protocol.VcsDiffOmitted),
    omitted_max: usize,
) Error!bool {
    var inspected: u32 = 0;
    var truncated = false;
    var parts = std.mem.splitScalar(u8, names, 0);
    while (parts.next()) |name| {
        if (name.len == 0 or needs_quote(name)) continue;
        if (inspected == FILES_MAX) return truncated;
        inspected += 1;
        const full = try std.fs.path.join(arena, &.{ dir, name });
        const data = try read_text(io, arena, full) orelse continue;
        if (!truncated) {
            const patch = try added_patch(arena, name, data);
            if (out.items.len + patch.len <= bytes_max) {
                try out.appendSlice(arena, patch);
                continue;
            }
            truncated = true;
        }
        if (omitted.items.len < omitted_max) {
            try omitted.append(arena, .{
                .path = try arena.dupe(u8, name),
                .added = @intCast(text_line_count(data)),
                .removed = 0,
                .binary = false,
                .is_test = diff_meta.is_test_file(name),
            });
        }
    }
    return truncated;
}

fn text_line_count(data: []const u8) usize {
    if (data.len == 0) return 0;
    const body = if (data[data.len - 1] == '\n') data[0 .. data.len - 1] else data;
    return std.mem.countScalar(u8, body, '\n') + 1;
}

/// Git quotes a path with a control byte, a quote or a backslash (core.quotePath=false).
fn needs_quote(name: []const u8) bool {
    for (name) |c| {
        if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') return true;
    }
    return false;
}

/// The bytes of a regular text file within the limits; null: left out.
fn read_text(io: std.Io, arena: std.mem.Allocator, path: []const u8) Error!?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const kind = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    if (kind.kind != .file or kind.size > FILE_BYTES_MAX) return null;
    const file = cwd.openFile(io, path, .{ .follow_symlinks = false }) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or stat.size > FILE_BYTES_MAX) return null;
    const data = try arena.alloc(u8, @intCast(stat.size));
    const read = file.readPositionalAll(io, data, 0) catch return null;
    if (read != data.len) return null;
    const probe = data[0..@min(data.len, BINARY_PROBE)];
    if (std.mem.findScalar(u8, probe, 0) != null) return null;
    return data;
}

/// A unified patch that adds `data` as the new file `name`, in git's own form.
fn added_patch(arena: std.mem.Allocator, name: []const u8, data: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "diff --git a/{s} b/{s}\nnew file mode 100644\n", .{ name, name });
    if (data.len == 0) return out.items;
    const body = if (data[data.len - 1] == '\n') data[0 .. data.len - 1] else data;
    const lines = std.mem.countScalar(u8, body, '\n') + 1;
    try out.print(arena, "--- /dev/null\n+++ b/{s}\n", .{name});
    if (lines == 1) {
        try out.appendSlice(arena, "@@ -0,0 +1 @@\n");
    } else {
        try out.print(arena, "@@ -0,0 +1,{d} @@\n", .{lines});
    }
    var rows = std.mem.splitScalar(u8, body, '\n');
    while (rows.next()) |row| {
        try out.append(arena, '+');
        try out.appendSlice(arena, row);
        try out.append(arena, '\n');
    }
    if (body.len == data.len) try out.appendSlice(arena, "\\ No newline at end of file\n");
    return out.items;
}

// reference: src/git/git_test.odin:206 (test_added_patch); the Zig patch has git's own
// `diff --git` and `new file mode` lines and its `+1` form for one line, which the parsers need.
test "untracked: added patch of text, one line, no final newline and an empty file" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const head = "diff --git a/a/b.txt b/a/b.txt\nnew file mode 100644\n";
    try testing.expectEqualStrings(
        head ++ "--- /dev/null\n+++ b/a/b.txt\n@@ -0,0 +1,2 @@\n+one\n+two\n",
        try added_patch(arena, "a/b.txt", "one\ntwo\n"),
    );
    try testing.expectEqualStrings(
        "diff --git a/nl b/nl\nnew file mode 100644\n--- /dev/null\n+++ b/nl\n@@ -0,0 +1 @@\n+\n",
        try added_patch(arena, "nl", "\n"),
    );
    try testing.expectEqualStrings(
        "diff --git a/x b/x\nnew file mode 100644\n--- /dev/null\n+++ b/x\n@@ -0,0 +1 @@\n" ++
            "+no newline\n\\ No newline at end of file\n",
        try added_patch(arena, "x", "no newline"),
    );
    try testing.expectEqualStrings(
        "diff --git a/empty b/empty\nnew file mode 100644\n",
        try added_patch(arena, "empty", ""),
    );
}
