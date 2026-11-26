//! The format-on-edit note: check formats a file with a format_on checker; an edit that then
//! fails to match in that file gets one line naming the formatter and the lines it changed, so
//! the model reads them again instead of retrying the old text.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const lsp_config = @import("../lsp/config.zig");
const platform_paths = @import("../platform/paths.zig");

/// The most line ranges a note names; one more range ends the list with "…".
pub const RANGES_MAX = 6;
/// The most cells of the line diff's LCS table. A larger middle is one replace: the
/// formatter's change there is then all or nothing.
pub const LCS_MAX = 4_000_000;
/// The most bytes of a file that a snapshot keeps (the formatter's own input limit).
pub const FILE_BYTES_MAX = 1024 * 1024;
const NOTE_TAIL = " at the last check; read those lines again before the next edit.";

/// The text of a file before check runs.
pub const Snapshot = struct { file: []const u8, text: []const u8 };
/// The note of a file check formatted: `file` is its absolute path.
pub const Note = struct { file: []const u8, text: []const u8 };

pub const Op = enum(u8) { equal, delete, insert };
/// A run of one op: old lines a_lo..a_hi, new lines b_lo..b_hi.
pub const Edit = struct { op: Op, a_lo: u32, a_hi: u32, b_lo: u32, b_hi: u32 };

/// The text of each file that check may format (a file of a format_on checker), before check
/// runs.
pub fn snapshots(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    checkers: []const config.Checker,
    cwd: []const u8,
    paths: []const []const u8,
) Allocator.Error![]const Snapshot {
    var out: std.ArrayList(Snapshot) = .empty;
    for (paths) |path| {
        const file = try real(arena, io, try std.fs.path.resolve(arena, &.{ cwd, path }));
        const checker = try check_for(arena, io, path_env, checkers, file) orelse continue;
        if (!checker.format_on or checker.format.len == 0) continue;
        const text = read_file(arena, io, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => continue,
        };
        try out.append(arena, .{ .file = file, .text = text });
    }
    return out.items;
}

/// The notes of the files check formatted (its "formatted <path> (N lines)" lines). before:
/// the snapshots; a file without one gets a count only.
pub fn notes(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    checkers: []const config.Checker,
    cwd: []const u8,
    check_text: []const u8,
    before: []const Snapshot,
) Allocator.Error![]const Note {
    var out: std.ArrayList(Note) = .empty;
    var lines = std.mem.splitScalar(u8, check_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "formatted ")) continue;
        if (!std.mem.endsWith(u8, line, " lines)")) continue;
        const at = std.mem.findLast(u8, line, " (") orelse continue;
        if (at < "formatted ".len) continue;
        const shown = line["formatted ".len..at];
        const file = try real(arena, io, try std.fs.path.resolve(arena, &.{ cwd, shown }));
        const checker = try check_for(arena, io, path_env, checkers, file);
        var who: ?[]const u8 = null;
        if (checker) |item| {
            if (item.format.len > 0) who = item.format[0];
        }
        var span = try arena.print("{s} lines", .{line[at + 2 .. line.len - " lines)".len]});
        for (before) |snapshot| {
            if (!std.mem.eql(u8, snapshot.file, file)) continue;
            const now = read_file(arena, io, file) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreadable => break,
            };
            const ranges = try changed_ranges(arena, snapshot.text, now);
            if (ranges.len > 0) span = try arena.print("lines {s}", .{ranges});
            break;
        }
        const name = if (who) |program| std.fs.path.basename(program) else "the formatter";
        try out.append(arena, .{
            .file = file,
            .text = try arena.print(
                "{s} reformatted {s} of {s}" ++ NOTE_TAIL,
                .{ name, span, shown },
            ),
        });
    }
    return out.items;
}

/// The new text's lines that differ from old: "3-5, 9" (1-based; a removal names the line after
/// it).
pub fn changed_ranges(
    arena: Allocator,
    old: []const u8,
    new: []const u8,
) Allocator.Error![]const u8 {
    const edits = try line_edits(arena, try split_lines(arena, old), try split_lines(arena, new));
    var spans: std.ArrayList([2]u32) = .empty;
    for (edits) |edit| {
        if (edit.op == .equal) continue;
        const lo = edit.b_lo + 1;
        const hi = @max(edit.b_hi, edit.b_lo + 1);
        if (spans.items.len > 0 and lo <= spans.items[spans.items.len - 1][1]) {
            // the insert half of a replace
            const last = &spans.items[spans.items.len - 1];
            last[1] = @max(last[1], hi);
            continue;
        }
        try spans.append(arena, .{ lo, hi });
    }
    var out: std.ArrayList(u8) = .empty;
    for (spans.items, 0..) |span, index| {
        if (index > 0) try out.appendSlice(arena, ", ");
        if (index >= RANGES_MAX) {
            try out.appendSlice(arena, "…");
            break;
        }
        if (span[1] == span[0]) {
            try out.print(arena, "{d}", .{span[0]});
        } else {
            try out.print(arena, "{d}-{d}", .{ span[0], span[1] });
        }
    }
    return out.items;
}

/// The edits turning a into b, in order, runs merged (deletes before inserts in a replace): the
/// common prefix and suffix are set aside, the middle is an LCS table.
pub fn line_edits(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) Allocator.Error![]const Edit {
    assert(a.len < std.math.maxInt(u32));
    assert(b.len < std.math.maxInt(u32));
    var out: std.ArrayList(Edit) = .empty;
    var pre: usize = 0;
    while (pre < a.len and pre < b.len and std.mem.eql(u8, a[pre], b[pre])) pre += 1;
    var suf: usize = 0;
    while (suf < a.len - pre and suf < b.len - pre and
        std.mem.eql(u8, a[a.len - 1 - suf], b[b.len - 1 - suf])) suf += 1;
    try push(arena, &out, .equal, 0, pre, 0, pre);
    const x0 = pre;
    const x1 = a.len - suf;
    const y0 = pre;
    const y1 = b.len - suf;
    const n = x1 - x0;
    const m = y1 - y0;
    if (n == 0 or m == 0 or n * m > LCS_MAX) {
        try push(arena, &out, .delete, x0, x1, y0, y0);
        try push(arena, &out, .insert, x1, x1, y0, y1);
    } else {
        // table[i * width + j] = LCS of a[x0 + i .. x1] and b[y0 + j .. y1]
        const width = m + 1;
        const table = try arena.alloc(u32, (n + 1) * width);
        @memset(table, 0);
        var row = n;
        while (row > 0) {
            row -= 1;
            var column = m;
            while (column > 0) {
                column -= 1;
                const cell = row * width + column;
                table[cell] = if (std.mem.eql(u8, a[x0 + row], b[y0 + column]))
                    table[cell + width + 1] + 1
                else
                    @max(table[cell + width], table[cell + 1]);
            }
        }
        var i: usize = 0;
        var j: usize = 0;
        while (i < n or j < m) {
            if (i < n and j < m and std.mem.eql(u8, a[x0 + i], b[y0 + j])) {
                try push(arena, &out, .equal, x0 + i, x0 + i + 1, y0 + j, y0 + j + 1);
                i += 1;
                j += 1;
            } else if (j >= m or
                (i < n and table[(i + 1) * width + j] >= table[i * width + j + 1]))
            {
                try push(arena, &out, .delete, x0 + i, x0 + i + 1, y0 + j, y0 + j);
                i += 1;
            } else {
                try push(arena, &out, .insert, x0 + i, x0 + i, y0 + j, y0 + j + 1);
                j += 1;
            }
        }
    }
    try push(arena, &out, .equal, a.len - suf, a.len, b.len - suf, b.len);
    return out.items;
}

fn push(
    arena: Allocator,
    out: *std.ArrayList(Edit),
    op: Op,
    a_lo: usize,
    a_hi: usize,
    b_lo: usize,
    b_hi: usize,
) Allocator.Error!void {
    if (a_lo == a_hi and b_lo == b_hi) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.op == op and last.a_hi == a_lo and last.b_hi == b_lo) {
            last.a_hi = @intCast(a_hi);
            last.b_hi = @intCast(b_hi);
            return;
        }
    }
    try out.append(arena, .{
        .op = op,
        .a_lo = @intCast(a_lo),
        .a_hi = @intCast(a_hi),
        .b_lo = @intCast(b_lo),
        .b_hi = @intCast(b_hi),
    });
}

/// The lines of text split at "\n", each without a final "\r"; a final newline gives a last
/// empty line.
fn split_lines(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| try out.append(arena, std.mem.trimEnd(u8, line, "\r"));
    return out.items;
}

/// The first enabled checker of a file whose program is there.
fn check_for(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    checkers: []const config.Checker,
    file: []const u8,
) Allocator.Error!?*const config.Checker {
    for (checkers) |*checker| {
        if (!checker.enabled or checker.run.len == 0 or !checker.matches(file)) continue;
        const program = try lsp_config.find_program(arena, io, path_env, checker.run[0]);
        if (program != null) return checker;
    }
    return null;
}

/// The absolute path with its links resolved, or the path itself when it cannot be resolved.
pub fn real(arena: Allocator, io: Io, path: []const u8) Allocator.Error![]const u8 {
    return platform_paths.real_path(arena, io, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => path,
    };
}

const ReadError = error{ OutOfMemory, Unreadable };

fn read_file(arena: Allocator, io: Io, file: []const u8) ReadError![]const u8 {
    const info = Io.Dir.cwd().statFile(io, file, .{}) catch return error.Unreadable;
    if (info.kind != .file) return error.Unreadable;
    const limit: std.Io.Limit = .limited(FILE_BYTES_MAX);
    return Io.Dir.cwd().readFileAlloc(io, file, arena, limit) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
}

const testing = std.testing;

test "checks format note: changed ranges" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try testing.expectEqualStrings("2", try changed_ranges(arena, "a\nb\nc\nd\n", "a\nB\nc\nd\n"));
    const added = try changed_ranges(arena, "a\nb\nc\nd\n", "a\nB\nC\nX\nd\n");
    try testing.expectEqualStrings("2-4", added);
    const apart = try changed_ranges(arena, "a\nb\nc\nd\ne\n", "a\nc\nd\nE\n");
    try testing.expectEqualStrings("2, 4", apart);
    try testing.expectEqualStrings("", try changed_ranges(arena, "a\n", "a\n"));
}

test "checks format note: line edits rebuild the new lines" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const cases = [_][2][]const []const u8{
        .{ &.{ "a", "b", "c" }, &.{ "a", "x", "c" } },
        .{ &.{ "a", "b", "c" }, &.{ "a", "b", "c", "d" } },
        .{ &.{}, &.{"a"} },
        .{ &.{ "a", "b" }, &.{} },
        .{ &.{ "x", "a", "y", "b", "z" }, &.{ "a", "q", "b", "r" } },
        .{ &.{ "a", "b", "c", "d", "e" }, &.{ "e", "d", "c", "b", "a" } },
    };
    for (cases) |case| {
        var built: std.ArrayList(u8) = .empty;
        for (try line_edits(arena, case[0], case[1])) |edit| switch (edit.op) {
            .equal => for (case[0][edit.a_lo..edit.a_hi]) |line| try built.appendSlice(arena, line),
            .insert => for (case[1][edit.b_lo..edit.b_hi]) |line| {
                try built.appendSlice(arena, line);
            },
            .delete => {},
        };
        try testing.expectEqualStrings(try std.mem.concat(arena, u8, case[1]), built.items);
    }
}

// check's "formatted" line becomes a note with the formatter and the lines it changed.
test "checks format note: notes name the formatter and the changed lines" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.go", .data = "package a\nfunc f() {\nx:=1\n}\n" });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = try arena.dupe(u8, buffer[0..length]);
    const file = try std.fs.path.join(arena, &.{ root, "a.go" });
    var checker: config.Checker = .{
        .id = "go",
        .run = &.{"/bin/sh"},
        .format = &.{"/usr/local/bin/gofmt"},
        .format_on = true,
    };
    try checker.include.append(arena, "*.go");
    const checkers: []const config.Checker = &.{checker};
    const before = try snapshots(arena, io, "", checkers, root, &.{ "a.go", "b.txt" });
    try testing.expectEqual(1, before.len);
    const formatted = "package a\n\nfunc f() {\n\tx := 1\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.go", .data = formatted });
    const text = "formatted a.go (2 lines)\ngo .: no problems (0.1 s)";
    const with = try notes(arena, io, "", checkers, root, text, before);
    try testing.expectEqual(1, with.len);
    try testing.expectEqualStrings(file, with[0].file);
    const lines_note = "gofmt reformatted lines 2, 4 of a.go" ++ NOTE_TAIL;
    try testing.expectEqualStrings(lines_note, with[0].text);
    const without = try notes(arena, io, "", checkers, root, "formatted a.go (2 lines)", &.{});
    try testing.expectEqual(1, without.len);
    const count_note = "gofmt reformatted 2 lines of a.go" ++ NOTE_TAIL;
    try testing.expectEqualStrings(count_note, without[0].text);
}
