//! The unified patch of a file change: the line hunks that differ from the old text to the new
//! one, with CONTEXT lines around each. The diff is Myers' greedy O((N+M)D) shortest edit
//! script (E. Myers, "An O(ND) Difference Algorithm and Its Variations", 1986), run on the lines
//! between the common head and tail. Past EDITS_MAX edits or COMPARES_MAX line compares the
//! middle goes out whole as removed and added lines: a coarse patch, still true but not the
//! shortest one.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Unchanged lines shown around a change.
pub const CONTEXT: u32 = 3;
/// The most lines of a side the diff reads; a larger file gets no patch.
pub const LINES_MAX: u32 = 200_000;
/// The most line edits the search tries; its trace holds about EDITS_MAX² entries.
pub const EDITS_MAX: u32 = 1000;
/// The most line compares the search makes. Without it, EDITS_MAX steps over long runs of
/// equal lines make up to (2 * EDITS_MAX + 1) * LINES_MAX compares, about 4e8.
pub const COMPARES_MAX: u32 = 4_000_000;
/// The most lines of a patch after its headers; the rest is cut with CUT_MARK.
pub const PATCH_LINES_MAX: u32 = 2000;
/// The most bytes of a patch; the rest is cut with CUT_MARK.
pub const PATCH_BYTES_MAX: u32 = 16 * 1024;
/// The bytes a hunk keeps free for its header and the cut mark.
const RESERVE_BYTES: u32 = 96;
/// The last line of a cut patch, with the count of patch lines not shown. A unified patch
/// reader skips a line that starts with `\`.
pub const CUT_MARK = "\\ patch cut: {d} more lines not shown\n";

pub const OpKind = enum(u8) { equal, delete, insert };

/// One line of the edit script: `equal` and `delete` name an old line, `insert` a new line.
pub const Op = struct { kind: OpKind, line: u32 };

/// Compare complete lines so a change to the final newline is also an edit.
pub fn edits(arena: Allocator, old: []const []const u8, new: []const []const u8) Allocator.Error!?[]const Op {
    if (old.len > LINES_MAX or new.len > LINES_MAX) return null;
    const made = try script(arena, old, new, COMPARES_MAX);
    // Without precise matches, formatting could change lines that were not edited.
    return if (made.coarse) null else made.ops;
}

/// A patch and how it was made.
pub const Patch = struct {
    text: []const u8,
    /// The search stopped at EDITS_MAX or COMPARES_MAX: the lines between the common head and
    /// tail go out as one removed and added block.
    coarse: bool,
    added: u32 = 0,
    removed: u32 = 0,
};

/// The patch from `old` to `new`; "" when no line differs; null when a side has more than
/// LINES_MAX lines.
pub fn patch(arena: Allocator, old: []const u8, new: []const u8) error{OutOfMemory}!?Patch {
    return patch_with_context(arena, old, new, CONTEXT);
}

/// The patch from `old` to `new` with a configurable number of unchanged `context` lines around
/// each change; "" when no line differs; null when a side has more than LINES_MAX lines.
pub fn patch_with_context(
    arena: Allocator,
    old: []const u8,
    new: []const u8,
    context: u32,
) error{OutOfMemory}!?Patch {
    return patch_with_compare(arena, old, new, old, new, context);
}

/// Computes the edit script on `old_compare`/`new_compare` (which must have the same line counts
/// as `old_display`/`new_display`) and renders unified hunks using the original display lines.
pub fn patch_with_compare(
    arena: Allocator,
    old_display: []const u8,
    new_display: []const u8,
    old_compare: []const u8,
    new_compare: []const u8,
    context: u32,
) error{OutOfMemory}!?Patch {
    const a_disp = (try split_lines(arena, old_display)) orelse return null;
    const b_disp = (try split_lines(arena, new_display)) orelse return null;
    const a_had_nl = old_display.len > 0 and old_display[old_display.len - 1] == '\n';
    const b_had_nl = new_display.len > 0 and new_display[new_display.len - 1] == '\n';
    const a_cmp = (try split_lines_matching(
        arena,
        old_compare,
        a_disp.len,
        a_had_nl,
    )) orelse return null;
    const b_cmp = (try split_lines_matching(
        arena,
        new_compare,
        b_disp.len,
        b_had_nl,
    )) orelse return null;
    assert(a_disp.len == a_cmp.len);
    assert(b_disp.len == b_cmp.len);
    const made = try script(arena, a_cmp, b_cmp, COMPARES_MAX);
    var added: u32 = 0;
    var removed: u32 = 0;
    for (made.ops) |op| {
        switch (op.kind) {
            .insert => added += 1,
            .delete => removed += 1,
            .equal => {},
        }
    }
    const clamped: usize = @min(context, LINES_MAX);
    return .{
        .text = try render(arena, a_disp, b_disp, made.ops, clamped),
        .coarse = made.coarse,
        .added = added,
        .removed = removed,
    };
}

fn split_lines_matching(
    arena: Allocator,
    text: []const u8,
    expected_len: usize,
    had_trailing_nl: bool,
) error{OutOfMemory}!?[]const []const u8 {
    if (expected_len == 0) return &.{};
    if (text.len == 0) {
        if (expected_len == 1) return &.{""};
        return null;
    }
    const body = if (had_trailing_nl and text[text.len - 1] == '\n')
        text[0 .. text.len - 1]
    else
        text;
    const count = std.mem.countScalar(u8, body, '\n') + 1;
    if (count > LINES_MAX or count != expected_len) return null;
    const lines = try arena.alloc([]const u8, count);
    var it = std.mem.splitScalar(u8, body, '\n');
    for (lines) |*line| line.* = it.next().?;
    assert(it.next() == null);
    return lines;
}
/// The lines of `text` without their line ends; a last line end makes no empty line. Null:
/// more than LINES_MAX lines.
fn split_lines(arena: Allocator, text: []const u8) error{OutOfMemory}!?[]const []const u8 {
    if (text.len == 0) return &.{};
    const body = if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
    const count = std.mem.countScalar(u8, body, '\n') + 1;
    if (count > LINES_MAX) return null;
    const lines = try arena.alloc([]const u8, count);
    var it = std.mem.splitScalar(u8, body, '\n');
    for (lines) |*line| line.* = it.next().?;
    assert(it.next() == null);
    return lines;
}

/// An edit script, with the line compares its search made.
const Script = struct { ops: []const Op, coarse: bool, compares: u32 };

/// The edit script from `a` to `b`, in order, from a search of at most `compares_max` line
/// compares.
fn script(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
    compares_max: u32,
) error{OutOfMemory}!Script {
    var head: u32 = 0;
    while (head < a.len and head < b.len and std.mem.eql(u8, a[head], b[head])) head += 1;
    var tail: u32 = 0;
    while (tail < a.len - head and tail < b.len - head) : (tail += 1) {
        if (!std.mem.eql(u8, a[a.len - 1 - tail], b[b.len - 1 - tail])) break;
    }
    const a_end: u32 = @intCast(a.len - tail);
    const b_end: u32 = @intCast(b.len - tail);
    var ops: std.ArrayList(Op) = .empty;
    try ops.ensureTotalCapacity(arena, a.len + b.len);
    for (0..head) |line| ops.appendAssumeCapacity(.{ .kind = .equal, .line = @intCast(line) });
    var compares: u32 = 0;
    const search: Search = .{ .compares_max = compares_max };
    const a_middle = a[head..a_end];
    const b_middle = b[head..b_end];
    const shortest = try middle(arena, a_middle, b_middle, head, &ops, search, &compares);
    assert(compares <= compares_max);
    if (!shortest) {
        for (head..a_end) |line| {
            ops.appendAssumeCapacity(.{ .kind = .delete, .line = @intCast(line) });
        }
        for (head..b_end) |line| {
            ops.appendAssumeCapacity(.{ .kind = .insert, .line = @intCast(line) });
        }
    }
    for (a_end..a.len) |line| ops.appendAssumeCapacity(.{ .kind = .equal, .line = @intCast(line) });
    return .{ .ops = ops.items, .coarse = !shortest, .compares = compares };
}

/// The limits of one search.
const Search = struct { compares_max: u32 };

/// Appends the shortest edit script of `a` to `b` to `ops` (capacity reserved), with the
/// lines offset by `base`, and counts its line compares in `compares`. False: more than
/// EDITS_MAX edits or `search.compares_max` compares; `ops` is unchanged.
fn middle(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
    base: u32,
    ops: *std.ArrayList(Op),
    search: Search,
    compares: *u32,
) error{OutOfMemory}!bool {
    const n: i32 = @intCast(a.len);
    const m: i32 = @intCast(b.len);
    if (n == 0 and m == 0) return true;
    const d_max: i32 = @intCast(@min(EDITS_MAX, a.len + b.len));
    const offset = d_max + 1;
    const v = try arena.alloc(i32, @intCast(2 * d_max + 3));
    @memset(v, 0);
    // trace[d]: v over k in [-(d-1), d-1] before step d, from step 1 on.
    var trace: std.ArrayList(i32) = .empty;
    var starts: std.ArrayList(u32) = .empty;
    var found: ?i32 = null;
    var d: i32 = 0;
    search: while (d <= d_max) : (d += 1) {
        try starts.append(arena, @intCast(trace.items.len));
        if (d > 0) try trace.appendSlice(arena, v[@intCast(offset - d + 1)..@intCast(offset + d)]);
        var k: i32 = -d;
        while (k <= d) : (k += 2) {
            const at: usize = @intCast(offset + k);
            var x = if (k == -d or (k != d and v[at - 1] < v[at + 1])) v[at + 1] else v[at - 1] + 1;
            var y = x - k;
            while (x < n and y < m) {
                if (compares.* == search.compares_max) return false;
                compares.* += 1;
                if (!std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)])) break;
                x += 1;
                y += 1;
            }
            v[at] = x;
            if (x >= n and y >= m) {
                found = d;
                break :search;
            }
        }
    }
    const last = found orelse return false;
    // Walk back from (n, m); the ops come out last first.
    const first_op = ops.items.len;
    var x = n;
    var y = m;
    var step = last;
    while (step > 0) : (step -= 1) {
        const saved = trace.items[starts.items[@intCast(step)]..];
        // saved[j] is v at k = j - (step - 1).
        const k = x - y;
        const lower = step - 1;
        const down = k == -step or
            (k != step and saved[@intCast(k - 1 + lower)] < saved[@intCast(k + 1 + lower)]);
        const prev_k = if (down) k + 1 else k - 1;
        const prev_x = saved[@intCast(prev_k + lower)];
        const prev_y = prev_x - prev_k;
        while (x > prev_x and y > prev_y) {
            x -= 1;
            y -= 1;
            ops.appendAssumeCapacity(.{ .kind = .equal, .line = base + @as(u32, @intCast(x)) });
        }
        if (x == prev_x) {
            const line = base + @as(u32, @intCast(y - 1));
            ops.appendAssumeCapacity(.{ .kind = .insert, .line = line });
        } else {
            const line = base + @as(u32, @intCast(x - 1));
            ops.appendAssumeCapacity(.{ .kind = .delete, .line = line });
        }
        x = prev_x;
        y = prev_y;
    }
    while (x > 0 and y > 0) {
        x -= 1;
        y -= 1;
        ops.appendAssumeCapacity(.{ .kind = .equal, .line = base + @as(u32, @intCast(x)) });
    }
    assert(x == 0 and y == 0);
    std.mem.reverse(Op, ops.items[first_op..]);
    return true;
}

/// The hunks of `ops` as unified text, cut at PATCH_LINES_MAX lines or PATCH_BYTES_MAX bytes.
fn render(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
    ops: []const Op,
    context: usize,
) error{OutOfMemory}![]const u8 {
    // The old and new line before each op: the hunk headers read them.
    const a_at = try arena.alloc(u32, ops.len + 1);
    const b_at = try arena.alloc(u32, ops.len + 1);
    a_at[0] = 0;
    b_at[0] = 0;
    for (ops, 0..) |op, index| {
        a_at[index + 1] = a_at[index] + @intFromBool(op.kind != .insert);
        b_at[index + 1] = b_at[index] + @intFromBool(op.kind != .delete);
    }
    var out: std.ArrayList(u8) = .empty;
    var body: std.ArrayList(u8) = .empty;
    var shown: u32 = 0;
    var index: usize = 0;
    while (next_change(ops, index)) |change| {
        // A hunk: from `context` lines before the change to `context` lines after the last change
        // whose gap to the next is at most 2 * context equal lines.
        const start = change -| context;
        var end = change + 1;
        while (next_change(ops, end)) |following| {
            if (following - end > context *| 2) break;
            end = following + 1;
        }
        end = @min(end +| context, ops.len);
        body.clearRetainingCapacity();
        var cut_at: ?usize = null;
        for (ops[start..end], start..) |op, at| {
            const line = switch (op.kind) {
                .equal, .delete => a[op.line],
                .insert => b[op.line],
            };
            // Each byte of a line gives at least one byte: a line that cannot fit cuts here,
            // before its copy.
            const bytes_min = out.items.len + body.items.len + line.len + 2 + RESERVE_BYTES;
            if (shown == PATCH_LINES_MAX or bytes_min > PATCH_BYTES_MAX) {
                cut_at = at;
                break;
            }
            const sign: u8 = switch (op.kind) {
                .equal => ' ',
                .delete => '-',
                .insert => '+',
            };
            const kept = body.items.len;
            try body.append(arena, sign);
            try append_utf8(arena, &body, line);
            try body.append(arena, '\n');
            if (out.items.len + body.items.len + RESERVE_BYTES > PATCH_BYTES_MAX) {
                body.shrinkRetainingCapacity(kept);
                cut_at = at;
                break;
            }
            shown += 1;
        }
        const stop = cut_at orelse end;
        if (stop > start) {
            const old_lines: Range = .{ .start = a_at[start], .count = a_at[stop] - a_at[start] };
            const new_lines: Range = .{ .start = b_at[start], .count = b_at[stop] - b_at[start] };
            try header(arena, &out, old_lines, new_lines, body.items);
        }
        if (cut_at) |at| {
            try out.print(arena, CUT_MARK, .{lines_left(ops, at, end, context)});
            break;
        }
        index = end;
    }
    return out.items;
}

/// Appends `line` with each byte that starts no valid UTF-8 sequence as U+FFFD, in one pass:
/// the patch goes out in a JSON string, and JSON text is UTF-8. A file that is not binary can
/// still hold invalid UTF-8.
fn append_utf8(
    arena: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
) error{OutOfMemory}!void {
    try out.ensureUnusedCapacity(arena, line.len);
    var index: usize = 0;
    while (index < line.len) {
        const length: usize = std.unicode.utf8ByteSequenceLength(line[index]) catch 0;
        if (length > 0 and index + length <= line.len) {
            const sequence = line[index..][0..length];
            if (std.unicode.utf8Decode(sequence)) |_| {
                try out.appendSlice(arena, sequence);
                index += length;
                continue;
            } else |_| {}
        }
        try out.appendSlice(arena, &std.unicode.replacement_character_utf8);
        index += 1;
    }
}

/// The index of the first op from `from` on that is not equal.
fn next_change(ops: []const Op, from: usize) ?usize {
    for (ops[@min(from, ops.len)..], @min(from, ops.len)..) |op, index| {
        if (op.kind != .equal) return index;
    }
    return null;
}

/// The lines of one side of a hunk: the line before its first one and their count.
const Range = struct { start: u32, count: u32 };

fn header(
    arena: Allocator,
    out: *std.ArrayList(u8),
    old_lines: Range,
    new_lines: Range,
    body: []const u8,
) error{OutOfMemory}!void {
    // A side with no lines names the line before the hunk, as unified diffs do.
    try out.print(arena, "@@ -{d},{d} +{d},{d} @@\n", .{
        if (old_lines.count > 0) old_lines.start + 1 else old_lines.start,
        old_lines.count,
        if (new_lines.count > 0) new_lines.start + 1 else new_lines.start,
        new_lines.count,
    });
    try out.appendSlice(arena, body);
}

/// The patch lines from op `at` to the end of its hunk `end` and in the hunks after it.
fn lines_left(ops: []const Op, at: usize, end: usize, context: usize) usize {
    var count = end - at;
    var index = end;
    while (next_change(ops, index)) |change| {
        const start = @max(change -| context, index);
        var stop = change + 1;
        while (next_change(ops, stop)) |following| {
            if (following - stop > context *| 2) break;
            stop = following + 1;
        }
        stop = @min(stop +| context, ops.len);
        count += stop - start;
        index = stop;
    }
    return count;
}

const testing = std.testing;

fn expect_patch(expected: []const u8, old: []const u8, new: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const made = (try patch(arena_state.allocator(), old, new)).?;
    try testing.expectEqualStrings(expected, made.text);
    try testing.expect(!made.coarse);
}

test "line diff: one changed line in the middle has 3 lines of context" {
    try expect_patch(
        "@@ -2,7 +2,7 @@\n b\n c\n d\n-e\n+E\n f\n g\n h\n",
        "a\nb\nc\nd\ne\nf\ng\nh\ni\n",
        "a\nb\nc\nd\nE\nf\ng\nh\ni\n",
    );
}

test "line diff: a new file is all added lines; no change is no patch" {
    try expect_patch("@@ -0,0 +1,2 @@\n+x\n+y\n", "", "x\ny\n");
    try expect_patch("@@ -1,2 +0,0 @@\n-x\n-y\n", "x\ny", "");
    try expect_patch("", "same\n", "same\n");
}

test "line diff: lines kept between two changes are context; far changes are two hunks" {
    try expect_patch("@@ -1,4 +1,4 @@\n-a\n+A\n b\n c\n-d\n+D\n", "a\nb\nc\nd\n", "A\nb\nc\nD\n");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    for (0..20) |i| try old.print(arena, "l{d}\n", .{i});
    const new = try std.mem.replaceOwned(
        u8,
        arena,
        try std.mem.replaceOwned(u8, arena, old.items, "l1\n", "x\n"),
        "l18\n",
        "y\n",
    );
    const expected = "@@ -1,5 +1,5 @@\n l0\n-l1\n+x\n l2\n l3\n l4\n" ++
        "@@ -16,5 +16,5 @@\n l15\n l16\n l17\n-l18\n+y\n l19\n";
    try testing.expectEqualStrings(expected, (try patch(arena, old.items, new)).?.text);
}

test "line diff: invalid UTF-8 in a line goes out as U+FFFD; valid text is kept" {
    // A stray byte, a cut sequence at the line end, an encoded surrogate and an overlong form.
    const replaced = "@@ -0,0 +1,4 @@\n+a\u{FFFD}b\n+\u{20AC}\u{FFFD}\u{FFFD}\n" ++
        "+\u{FFFD}\u{FFFD}\u{FFFD}\n+\u{FFFD}\u{FFFD}\n";
    try expect_patch(replaced, "", "a\xffb\n\xe2\x82\xac\xe2\x82\n\xed\xa0\x80\n\xc0\xaf\n");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = (try patch(arena_state.allocator(), "\xff\n", "ok\n")).?.text;
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    try testing.expectEqualStrings("@@ -1,1 +1,1 @@\n-\u{FFFD}\n+ok\n", text);
}

test "line diff: an insert and a delete find the shortest script" {
    try expect_patch("@@ -1,3 +1,3 @@\n+z\n a\n b\n-c\n", "a\nb\nc\n", "z\na\nb\n");
}

test "line diff: a long patch is cut at PATCH_LINES_MAX lines with the mark" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var new: std.ArrayList(u8) = .empty;
    for (0..PATCH_LINES_MAX + 10) |i| try new.print(arena, "n{d}\n", .{i});
    const text = (try patch(arena, "", new.items)).?.text;
    try testing.expect(std.mem.startsWith(u8, text, "@@ -0,0 +1,2000 @@\n+n0\n"));
    try testing.expect(
        std.mem.endsWith(u8, text, "+n1999\n\\ patch cut: 10 more lines not shown\n"),
    );
    try testing.expectEqual(@as(usize, PATCH_LINES_MAX + 2), std.mem.countScalar(u8, text, '\n'));
}

test "line diff: a patch is cut at PATCH_BYTES_MAX bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = try arena.alloc(u8, 1000);
    @memset(line, 'x');
    var new: std.ArrayList(u8) = .empty;
    for (0..100) |_| {
        try new.appendSlice(arena, line);
        try new.append(arena, '\n');
    }
    const text = (try patch(arena, "", new.items)).?.text;
    try testing.expect(text.len <= PATCH_BYTES_MAX);
    try testing.expect(std.mem.startsWith(u8, text, "@@ -0,0 +1,16 @@\n"));
    try testing.expect(std.mem.endsWith(u8, text, "\\ patch cut: 84 more lines not shown\n"));
}

test "line diff: a side with more than LINES_MAX lines gets no patch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lines = try arena.alloc(u8, LINES_MAX + 1);
    @memset(lines, '\n');
    try testing.expectEqual(@as(?Patch, null), try patch(arena, "", lines));
    try testing.expectEqual(@as(?Patch, null), try patch(arena, lines, ""));
    // At LINES_MAX lines the patch is made.
    try testing.expect((try patch(arena, "", lines[0..LINES_MAX])) != null);
}

test "line diff: past EDITS_MAX the middle is removed and added whole" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..EDITS_MAX) |i| {
        try old.print(arena, "a{d}\nk\n", .{i});
        try new.print(arena, "b{d}\nk\n", .{i});
    }
    const made = (try patch(arena, old.items, new.items)).?;
    try testing.expect(made.coarse);
    const text = made.text;
    // The last "k" is the common tail; the 1999 lines before it are removed first.
    try testing.expectEqual(@as(usize, EDITS_MAX * 2 - 1), std.mem.count(u8, text, "\n-"));
    // The cut hunk's header counts the lines it shows: 1999 removed and 1 added.
    try testing.expect(std.mem.startsWith(u8, text, "@@ -1,1999 +1,1 @@\n-a0\n-k\n"));
    try testing.expect(
        std.mem.endsWith(u8, text, "\n+b0\n\\ patch cut: 1999 more lines not shown\n"),
    );
    // The interleaved changes stay in the compare budget.
    const searched = try script_of(arena, old.items, new.items, COMPARES_MAX);
    try testing.expect(searched.coarse);
    try testing.expect(searched.compares <= COMPARES_MAX);
}

fn script_of(arena: Allocator, old: []const u8, new: []const u8, compares_max: u32) !Script {
    const a = (try split_lines(arena, old)).?;
    const b = (try split_lines(arena, new)).?;
    return script(arena, a, b, compares_max);
}

test "line diff: two 2000-line files that share nothing give a coarse patch in the budget" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..2000) |i| {
        try old.print(arena, "a{d}\n", .{i});
        try new.print(arena, "b{d}\n", .{i});
    }
    const searched = try script_of(arena, old.items, new.items, COMPARES_MAX);
    try testing.expect(searched.coarse);
    try testing.expect(searched.compares <= COMPARES_MAX);
    // One replace hunk: every old line is removed before the first new line is added.
    try testing.expectEqual(4000, searched.ops.len);
    for (searched.ops[0..2000]) |op| try testing.expectEqual(OpKind.delete, op.kind);
    for (searched.ops[2000..]) |op| try testing.expectEqual(OpKind.insert, op.kind);
    const made = (try patch(arena, old.items, new.items)).?;
    try testing.expect(made.coarse);
    try testing.expect(std.mem.startsWith(u8, made.text, "@@ -1,"));
    try testing.expect(std.mem.find(u8, made.text, "\n-a0\n-a1\n") != null);
}

test "line diff: the compare budget stops the search with the coarse script" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const budget = 10_000;
    // Two 2000-line texts that share nothing: all removed, then all added.
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..2000) |i| {
        try old.print(arena, "a{d}\n", .{i});
        try new.print(arena, "b{d}\n", .{i});
    }
    const apart = try script_of(arena, old.items, new.items, budget);
    try testing.expect(apart.coarse);
    try testing.expectEqual(budget, apart.compares);
    try testing.expectEqual(4000, apart.ops.len);
    for (apart.ops[0..2000]) |op| try testing.expectEqual(OpKind.delete, op.kind);
    for (apart.ops[2000..]) |op| try testing.expectEqual(OpKind.insert, op.kind);
    // Interleaved changes: the common tail "k" stays, the 1999 lines before it are replaced.
    old.clearRetainingCapacity();
    new.clearRetainingCapacity();
    for (0..1000) |i| {
        try old.print(arena, "a{d}\nk\n", .{i});
        try new.print(arena, "b{d}\nk\n", .{i});
    }
    const interleaved = try script_of(arena, old.items, new.items, budget);
    try testing.expect(interleaved.coarse);
    try testing.expectEqual(budget, interleaved.compares);
    try testing.expectEqual(1999 + 1999 + 1, interleaved.ops.len);
    for (interleaved.ops[0..1999]) |op| try testing.expectEqual(OpKind.delete, op.kind);
    for (interleaved.ops[1999..3998]) |op| try testing.expectEqual(OpKind.insert, op.kind);
    try testing.expectEqual(OpKind.equal, interleaved.ops[3998].kind);
    // One changed line in 2000 stays in the same budget: the shortest script.
    old.clearRetainingCapacity();
    for (0..2000) |i| try old.print(arena, "l{d}\n", .{i});
    const one = try std.mem.replaceOwned(u8, arena, old.items, "\nl1000\n", "\nx\n");
    const small = try script_of(arena, old.items, one, budget);
    try testing.expect(!small.coarse);
    try testing.expect(small.compares <= budget);
    try testing.expectEqual(2001, small.ops.len);
}

test "line diff: real-size input hitting COMPARES_MAX falls back cleanly without OOM or hang" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `new` is a pure alternating 0/1 sequence while `old` flips phase every `block_len` (100)
    // lines. Every Myers diagonal walks a full 100-line equal snake at every step d, so the
    // search deterministically exhausts COMPARES_MAX (4,000,000) around d = 280 (well below
    // EDITS_MAX = 1000) on a compact 30,000-line input.
    const blocks: usize = 300;
    const block_len: usize = 100;
    const total_lines: usize = blocks * block_len;
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    try old.ensureTotalCapacity(arena, total_lines * 2 + 6);
    try new.ensureTotalCapacity(arena, total_lines * 2 + 6);
    for (0..blocks) |blk| {
        for (0..block_len) |t| {
            try old.appendSlice(arena, if ((blk + t) % 2 == 0) "0\n" else "1\n");
            try new.appendSlice(arena, if (t % 2 == 0) "0\n" else "1\n");
        }
    }
    try old.appendSlice(arena, "a_end\n");
    try new.appendSlice(arena, "b_end\n");

    const searched = try script_of(arena, old.items, new.items, COMPARES_MAX);
    try testing.expect(searched.coarse);
    try testing.expectEqual(COMPARES_MAX, searched.compares);
    // Block 0 matches identically (common head = 100); trailing sentinels prevent a common tail.
    const head: usize = block_len;
    const middle_lines = (total_lines + 1) - head;
    try testing.expectEqual(head + middle_lines * 2, searched.ops.len);
    for (searched.ops[0..head]) |op| try testing.expectEqual(OpKind.equal, op.kind);
    for (searched.ops[head .. head + middle_lines]) |op| {
        try testing.expectEqual(OpKind.delete, op.kind);
    }
    for (searched.ops[head + middle_lines ..]) |op| {
        try testing.expectEqual(OpKind.insert, op.kind);
    }

    const a_lines = (try split_lines(arena, old.items)).?;
    const b_lines = (try split_lines(arena, new.items)).?;
    try testing.expectEqual(@as(?[]const Op, null), try edits(arena, a_lines, b_lines));

    const made = (try patch(arena, old.items, new.items)).?;
    try testing.expect(made.coarse);
    try testing.expect(made.text.len <= PATCH_BYTES_MAX);
    try testing.expect(std.mem.startsWith(u8, made.text, "@@ -98,"));
    try testing.expect(std.mem.find(u8, made.text, "\\ patch cut: ") != null);
}
