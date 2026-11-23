//! Keep formatter changes on lines edited since the last commit.
const std = @import("std");
const diff = @import("../harness/line_diff.zig");
const Allocator = std.mem.Allocator;

pub const Result = struct { text: []const u8, lines: usize };

pub fn keep_blame(arena: Allocator, current: []const u8, base: ?[]const u8, formatted: []const u8) Allocator.Error!?Result {
    const before = try lines_of(arena, current);
    const after = try lines_of(arena, formatted);
    const operations = try diff.edits(arena, before, after) orelse return null;
    if (base == null) {
        var edits: usize = 0;
        var old: usize = 0;
        var new: usize = 0;
        for (operations) |op| switch (op.kind) {
            .equal => {
                edits += @max(old, new);
                old = 0;
                new = 0;
            },
            .delete => old += 1,
            .insert => new += 1,
        };
        return .{ .text = formatted, .lines = edits + @max(old, new) };
    }
    const touched = try mark_touched(arena, base.?, before) orelse return null;
    var writer: std.ArrayList(u8) = .empty;
    var edits: usize = 0;
    var old: usize = 0;
    var new: usize = 0;
    var start: usize = 0;
    while (start < operations.len) {
        if (operations[start].kind == .equal) {
            try writer.appendSlice(arena, before[old]);
            old += 1;
            new += 1;
            start += 1;
            continue;
        }
        const block = block_size(operations[start..]);
        const gone = before[old..][0..block.old];
        const added = after[new..][0..block.new];
        if (gone.len == added.len) {
            for (gone, added, touched[old..][0..gone.len]) |was, now, edited| {
                try writer.appendSlice(arena, if (edited) now else was);
                edits += @intFromBool(edited);
            }
        } else {
            const take = if (gone.len == 0)
                touched[old] or (old > 0 and touched[old - 1])
            else
                std.mem.findScalar(bool, touched[old..][0..gone.len], true) != null;
            for (if (take) added else gone) |line| try writer.appendSlice(arena, line);
            if (take) edits += @max(gone.len, added.len);
        }
        old += block.old;
        new += block.new;
        start += block.old + block.new;
    }
    return .{ .text = writer.items, .lines = edits };
}

fn mark_touched(arena: Allocator, base: []const u8, current: []const []const u8) Allocator.Error!?[]bool {
    const operations = try diff.edits(arena, try lines_of(arena, base), current) orelse return null;
    const touched = try arena.alloc(bool, current.len + 1);
    @memset(touched, false);
    var start: usize = 0;
    var line: usize = 0;
    while (start < operations.len) {
        if (operations[start].kind == .equal) {
            line += 1;
            start += 1;
            continue;
        }
        const block = block_size(operations[start..]);
        if (block.new > 0) {
            @memset(touched[line..][0..block.new], true);
        } else {
            if (line > 0) touched[line - 1] = true;
            touched[line] = true;
        }
        line += block.new;
        start += block.old + block.new;
    }
    return touched;
}

fn block_size(operations: []const diff.Op) struct { old: usize, new: usize } {
    var old: usize = 0;
    var new: usize = 0;
    for (operations) |op| switch (op.kind) {
        .equal => break,
        .delete => old += 1,
        .insert => new += 1,
    };
    return .{ .old = old, .new = new };
}

fn lines_of(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    if (text.len == 0) return &.{};
    const count = std.mem.countScalar(u8, text, '\n') + @intFromBool(text[text.len - 1] != '\n');
    const lines = try arena.alloc([]const u8, count);
    var body = text;
    for (lines) |*line| {
        const end = if (std.mem.findScalar(u8, body, '\n')) |index| index + 1 else body.len;
        line.* = body[0..end];
        body = body[end..];
    }
    return lines;
}

const testing = std.testing;

test "check format: only edited lines lose their original spacing" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const tracked = (try keep_blame(arena, "  kept\n   changed\n  kept too", "  kept\n   old\n  kept too", "kept\nchanged\nkept too\n")).?;
    try testing.expectEqualStrings("  kept\nchanged\n  kept too", tracked.text);
    try testing.expectEqual(1, tracked.lines);
    const added = (try keep_blame(arena, "  new\n  file", null, "new\nfile\n")).?;
    try testing.expectEqualStrings("new\nfile\n", added.text);
    try testing.expectEqual(2, added.lines);
    const deleted = (try keep_blame(arena, " before\n after\n last\n", " before\ngone\n after\n last\n", "before\nafter\nlast\n")).?;
    try testing.expectEqualStrings("before\nafter\n last\n", deleted.text);
    try testing.expectEqual(2, deleted.lines);
}
