//! File sections in the Git patch returned by vcs/diff. The patch and paths borrow the reply.
const std = @import("std");
const timeline = @import("timeline.zig");
const wire = @import("wire.zig");

pub const FileInput = struct {
    path: []const u8,
    add: u32 = 0,
    del: u32 = 0,
    patch: []const u8 = "",
    spans: []const timeline.CodeSpan = &.{},
};

pub const Error = std.mem.Allocator.Error || error{ BadPatch, TooManyFiles };

/// Git emits a/ and b/ with the same path because the server disables rename detection.
/// Split at their midpoint: either name may itself contain spaces or the text " b/".
fn path_of(names: []const u8) error{BadPatch}![]const u8 {
    const half = names.len / 2;
    if (half < 3 or names.len % 2 == 0 or names[half] != ' ') return error.BadPatch;
    const a = names[0..half];
    const b = names[half + 1 ..];
    const quoted = a[0] == '"';
    const i: usize = @intFromBool(quoted);
    if (quoted and (b[0] != '"' or a[half - 1] != '"')) return error.BadPatch;
    if (a[i] != 'a' or b[i] != 'b' or a[i + 1] != '/' or
        !std.mem.eql(u8, a[i + 1 ..], b[i + 1 ..])) return error.BadPatch;
    // Keep Git's escaped spelling of control bytes in display paths.
    if (half - i <= i + 2) return error.BadPatch;
    return a[i + 2 .. half - i];
}

pub fn files(arena: std.mem.Allocator, patch: []const u8, limit: usize) Error![]const FileInput {
    if (patch.len > wire.MESSAGE_BYTES_MAX) return error.BadPatch;
    var result: std.ArrayList(FileInput) = .empty;
    var offset: usize = 0;
    var start: usize = 0;
    var hunk = false;
    while (offset < patch.len) {
        const end = std.mem.findScalarPos(u8, patch, offset, '\n') orelse patch.len;
        const line = patch[offset..end];
        const prefix = "diff --git ";
        if (std.mem.startsWith(u8, line, prefix)) {
            if (result.items.len == limit) return error.TooManyFiles;
            if (result.items.len != 0) {
                result.items[result.items.len - 1].patch = patch[start..offset];
            }
            start = offset;
            hunk = false;
            try result.append(arena, .{ .path = try path_of(line[prefix.len..]) });
        } else if (result.items.len == 0) {
            return error.BadPatch;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            hunk = true;
        } else if (hunk and line.len > 0) {
            const file = &result.items[result.items.len - 1];
            switch (line[0]) {
                '+' => file.add += 1,
                '-' => file.del += 1,
                else => {},
            }
        }
        offset = end + 1;
    }
    if (result.items.len > 0) result.items[result.items.len - 1].patch = patch[start..];
    return result.items;
}

test "vcs/diff: split file sections including metadata and count only hunk lines" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const one = "diff --git a/one b/two b/one b/two\n" ++
        "--- a/one b/two\n+++ b/one b/two\n@@ -1 +1 @@\n---old\n+++new\n";
    const two = "diff --git a/x b/x\ndeleted file mode 100644\n";
    const found = try files(state.allocator(), one ++ two, 2);
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqualStrings("one b/two", found[0].path);
    try std.testing.expectEqualStrings(one, found[0].patch);
    try std.testing.expectEqualStrings(two, found[1].patch);
    try std.testing.expectEqual(1, found[0].add);
    try std.testing.expectEqual(1, found[0].del);
    try std.testing.expectError(error.TooManyFiles, files(state.allocator(), one ++ two, 1));
    try std.testing.expectError(error.BadPatch, files(state.allocator(), "diff --git ?", 1));
}
