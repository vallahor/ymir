//! Rope: UTF-8 text in a balanced B-tree. A leaf holds a chunk of at most `CHUNK_BYTES_MAX`
//! bytes cut at codepoint boundaries; a branch holds up to `BRANCH_CHILDREN_MAX` children. Each
//! node keeps the summary (bytes, newlines, codepoints) of its subtree, so an edit, a byte-to-line
//! or a line-to-byte lookup walks one root-to-leaf path: O(log n). Every leaf is at one depth.
//! Offsets are bytes; an offset inside a codepoint is `error.NotCharBoundary`. Each edit adds one
//! to `version` and widens the dirty line range that an incremental highlighter takes with
//! `take_dirty`. Nodes live in one array with typed indices and an intrusive free list; an edit
//! reserves its nodes before the first write, so a failed edit leaves the text unchanged.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Rope = @This();

pub const CHUNK_BYTES_MAX: u32 = 256;
/// A leaf other than the root holds at least this many bytes.
pub const CHUNK_BYTES_MIN: u32 = 64;
/// The most bytes one insert step puts in a leaf; half a chunk keeps a split under the chunk.
const PIECE_BYTES_MAX: u32 = CHUNK_BYTES_MAX / 2;
pub const BRANCH_CHILDREN_MAX: u32 = 16;
/// A branch other than the root holds at least this many children.
pub const BRANCH_CHILDREN_MIN: u32 = 4;
/// Branch levels over the leaves; the minimum fill keeps a 4 GiB text far below it.
pub const DEPTH_MAX: u32 = 24;
pub const BYTES_MAX: u32 = std.math.maxInt(u32) - 1;
const CLEAN: u32 = std.math.maxInt(u32);

comptime {
    // A split or a redistribution leaves both halves at or over the minimum.
    assert(CHUNK_BYTES_MAX / 2 - 3 >= CHUNK_BYTES_MIN);
    assert(PIECE_BYTES_MAX + CHUNK_BYTES_MAX <= 2 * CHUNK_BYTES_MAX);
    assert(BRANCH_CHILDREN_MAX / 2 >= BRANCH_CHILDREN_MIN);
    assert(CHUNK_BYTES_MAX <= std.math.maxInt(u16));
    assert(BRANCH_CHILDREN_MAX <= std.math.maxInt(u8));
}

pub const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    fn of(value: u32) NodeIndex {
        assert(value != std.math.maxInt(u32));
        return @fromBackingInt(value);
    }

    fn slot(index: NodeIndex) u32 {
        assert(index != .none);
        return @backingInt(index);
    }
};

/// The totals of a subtree.
pub const Summary = struct {
    bytes: u32 = 0,
    newlines: u32 = 0,
    chars: u32 = 0,

    pub fn of(text: []const u8) Summary {
        var out: Summary = .{ .bytes = @intCast(text.len) };
        for (text) |byte| {
            if (byte == '\n') out.newlines += 1;
            if (!is_continuation(byte)) out.chars += 1;
        }
        return out;
    }

    fn add(total: *Summary, part: Summary) void {
        total.bytes += part.bytes;
        total.newlines += part.newlines;
        total.chars += part.chars;
    }
};

/// Lines `from` to `to`, both included.
pub const LineRange = struct { from: u32, to: u32 };
/// Bytes `start` to `end`, `end` excluded.
pub const ByteRange = struct { start: u32, end: u32 };

pub const InsertError = Allocator.Error || error{
    OutOfBounds,
    NotCharBoundary,
    InvalidUtf8,
    TooLarge,
};
pub const DeleteError = error{ OutOfBounds, NotCharBoundary, InvalidRange };
pub const SliceError = error{ OutOfBounds, NotCharBoundary, InvalidRange, BufferTooSmall };
pub const LineError = error{OutOfBounds};
pub const CheckError = error{Corrupt};

const Leaf = struct {
    len: u16 = 0,
    bytes: [CHUNK_BYTES_MAX]u8 = undefined,

    fn text(leaf: *const Leaf) []const u8 {
        return leaf.bytes[0..leaf.len];
    }
};

const Branch = struct {
    len: u8 = 0,
    children: [BRANCH_CHILDREN_MAX]NodeIndex = undefined,

    fn items(branch: *const Branch) []const NodeIndex {
        return branch.children[0..branch.len];
    }

    fn insert_at(branch: *Branch, position: u32, child: NodeIndex) void {
        assert(branch.len < BRANCH_CHILDREN_MAX);
        assert(position <= branch.len);
        var index: u32 = branch.len;
        while (index > position) : (index -= 1) branch.children[index] = branch.children[index - 1];
        branch.children[position] = child;
        branch.len += 1;
    }

    fn remove_at(branch: *Branch, position: u32) void {
        assert(position < branch.len);
        var index = position;
        while (index + 1 < branch.len) : (index += 1) {
            branch.children[index] = branch.children[index + 1];
        }
        branch.len -= 1;
    }
};

const Body = union(enum) {
    leaf: Leaf,
    branch: Branch,
    /// A free node: the next free one.
    free: NodeIndex,
};

const Node = struct {
    summary: Summary = .{},
    body: Body,
};

const Step = struct { node: NodeIndex, child: u32 };

/// The branches from the root down to a leaf and the child taken at each.
const Path = struct {
    steps: [DEPTH_MAX]Step = undefined,
    len: u32 = 0,

    fn push(path: *Path, branch: NodeIndex, child: u32) void {
        assert(path.len < DEPTH_MAX);
        path.steps[path.len] = .{ .node = branch, .child = child };
        path.len += 1;
    }
};

/// At a chunk edge, `left` takes the leaf that ends at the offset, `right` the one after.
const Bias = enum { left, right };
const Found = struct { leaf: NodeIndex, local: u32 };

nodes: std.ArrayList(Node) = .empty,
free_head: NodeIndex = .none,
root: NodeIndex = .none,
/// Branch levels over the leaves: 0 when the root is a leaf.
height: u32 = 0,
/// One more after each edit.
version: u64 = 0,
/// The first line an edit changed since the last `take_dirty`; `CLEAN` when none.
dirty_from_line: u32 = CLEAN,
/// The last changed line, in the lines of the current text.
dirty_to_line: u32 = 0,

pub fn init(gpa: Allocator) Allocator.Error!Rope {
    var rope: Rope = .{};
    try rope.nodes.append(gpa, .{ .body = .{ .leaf = .{} } });
    rope.root = .of(0);
    return rope;
}

/// A rope that holds `text`, with no dirty lines.
pub fn from_text(gpa: Allocator, text: []const u8) InsertError!Rope {
    var rope: Rope = try .init(gpa);
    errdefer rope.deinit(gpa);
    try rope.insert(gpa, 0, text);
    _ = rope.take_dirty();
    return rope;
}

pub fn deinit(rope: *Rope, gpa: Allocator) void {
    rope.nodes.deinit(gpa);
    rope.* = undefined;
}

pub fn summary(rope: *const Rope) Summary {
    return rope.node_const(rope.root).summary;
}

pub fn byte_len(rope: *const Rope) u32 {
    return rope.summary().bytes;
}

pub fn char_count(rope: *const Rope) u32 {
    return rope.summary().chars;
}

/// The lines: one more than the newlines (an empty text has one empty line).
pub fn line_count(rope: *const Rope) u32 {
    return rope.summary().newlines + 1;
}

/// The branch levels over the leaves: each lookup visits `depth() + 1` nodes.
pub fn depth(rope: *const Rope) u32 {
    return rope.height;
}

/// True at 0, at the end, and before the first byte of a codepoint.
pub fn is_char_boundary(rope: *const Rope, offset: u32) bool {
    const len = rope.byte_len();
    if (offset == 0 or offset == len) return true;
    if (offset > len) return false;
    return !is_continuation(rope.byte_at(offset));
}

/// The boundary after the codepoint at `offset`.
pub fn next_boundary(rope: *const Rope, offset: u32) u32 {
    const len = rope.byte_len();
    assert(offset < len);
    var at = offset + 1;
    for (0..3) |_| {
        if (at == len or !is_continuation(rope.byte_at(at))) break;
        at += 1;
    }
    assert(rope.is_char_boundary(at));
    return at;
}

/// The boundary before the codepoint that ends at `offset`.
pub fn prev_boundary(rope: *const Rope, offset: u32) u32 {
    assert(offset > 0);
    assert(offset <= rope.byte_len());
    var at = offset - 1;
    for (0..3) |_| {
        if (at == 0 or !is_continuation(rope.byte_at(at))) break;
        at -= 1;
    }
    assert(rope.is_char_boundary(at));
    return at;
}

/// The line of the byte at `offset`: the newlines before it.
pub fn line_of_byte(rope: *const Rope, offset: u32) LineError!u32 {
    if (offset > rope.byte_len()) return error.OutOfBounds;
    var index = rope.root;
    var rest = offset;
    var line: u32 = 0;
    for (0..DEPTH_MAX + 1) |_| {
        switch (rope.node_const(index).body) {
            .leaf => |*leaf| {
                assert(rest <= leaf.len);
                return line + count_newlines(leaf.text()[0..rest]);
            },
            .branch => |*branch| {
                var child: u32 = 0;
                while (child + 1 < branch.len) : (child += 1) {
                    const part = rope.node_const(branch.children[child]).summary;
                    if (rest <= part.bytes) break;
                    rest -= part.bytes;
                    line += part.newlines;
                }
                index = branch.children[child];
            },
            .free => unreachable,
        }
    }
    unreachable;
}

/// The byte where `line` starts.
pub fn line_start(rope: *const Rope, line: u32) LineError!u32 {
    if (line >= rope.line_count()) return error.OutOfBounds;
    if (line == 0) return 0;
    return rope.newline_offset(line) + 1;
}

/// The bytes of `line`, its newline excluded.
pub fn line_byte_range(rope: *const Rope, line: u32) LineError!ByteRange {
    const start = try rope.line_start(line);
    const last = line + 1 == rope.line_count();
    const end = if (last) rope.byte_len() else rope.newline_offset(line + 1);
    assert(start <= end);
    return .{ .start = start, .end = end };
}

/// Copies bytes `start` to `end` into `out` and returns the copied part.
pub fn slice_into(rope: *const Rope, start: u32, end: u32, out: []u8) SliceError![]u8 {
    if (start > end) return error.InvalidRange;
    if (end > rope.byte_len()) return error.OutOfBounds;
    if (!rope.is_char_boundary(start)) return error.NotCharBoundary;
    if (!rope.is_char_boundary(end)) return error.NotCharBoundary;
    const total = end - start;
    if (out.len < total) return error.BufferTooSmall;
    if (total == 0) return out[0..0];
    var path: Path = .{};
    var found = rope.descend(start, .right, &path);
    var written: u32 = 0;
    while (written < total) {
        const leaf = &rope.node_const(found.leaf).body.leaf;
        const take = @min(leaf.len - found.local, total - written);
        @memcpy(out[written..][0..take], leaf.bytes[found.local..][0..take]);
        written += take;
        if (written == total) break;
        found = .{ .leaf = rope.next_leaf(&path), .local = 0 };
    }
    return out[0..total];
}

/// Inserts `text` at `offset`. On an error the text is unchanged.
pub fn insert(rope: *Rope, gpa: Allocator, offset: u32, text: []const u8) InsertError!void {
    if (offset > rope.byte_len()) return error.OutOfBounds;
    if (!rope.is_char_boundary(offset)) return error.NotCharBoundary;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (text.len > BYTES_MAX - rope.byte_len()) return error.TooLarge;
    if (text.len == 0) return;
    const from_line = rope.line_of_byte(offset) catch unreachable;
    var at = offset;
    // The pieces before a failed reservation go again: removing bytes takes no memory, and the
    // version and the dirty lines stay as they were.
    errdefer rope.remove_range(offset, at);
    var rest = text;
    while (rest.len > 0) {
        var take: usize = @min(rest.len, PIECE_BYTES_MAX);
        while (take < rest.len and is_continuation(rest[take])) take -= 1;
        assert(take > 0);
        // A leaf split, one split per branch level and a new root.
        try rope.nodes.ensureUnusedCapacity(gpa, rope.height + 2);
        rope.insert_piece(at, rest[0..take]);
        at += @intCast(take);
        rest = rest[take..];
    }
    const to_line = rope.line_of_byte(at) catch unreachable;
    rope.mark_dirty(from_line, to_line, @as(i64, to_line) - from_line);
    rope.version += 1;
}

/// Deletes bytes `start` to `end`. Takes no memory.
pub fn delete(rope: *Rope, start: u32, end: u32) DeleteError!void {
    if (start > end) return error.InvalidRange;
    if (end > rope.byte_len()) return error.OutOfBounds;
    if (!rope.is_char_boundary(start)) return error.NotCharBoundary;
    if (!rope.is_char_boundary(end)) return error.NotCharBoundary;
    if (start == end) return;
    const from_line = rope.line_of_byte(start) catch unreachable;
    const end_line = rope.line_of_byte(end) catch unreachable;
    rope.remove_range(start, end);
    rope.mark_dirty(from_line, from_line, @as(i64, from_line) - end_line);
    rope.version += 1;
}

/// Removes bytes `start` to `end` (checked boundaries) with no change to the version or the
/// dirty lines. Takes no memory.
fn remove_range(rope: *Rope, start: u32, end: u32) void {
    assert(start <= end);
    assert(rope.is_char_boundary(start) and rope.is_char_boundary(end));
    var stop = end;
    while (stop > start) {
        var path: Path = .{};
        const found = rope.descend(stop, .left, &path);
        assert(found.local > 0);
        const leaf_start = stop - found.local;
        const from = @max(start, leaf_start) - leaf_start;
        rope.remove_bytes(found.leaf, from, found.local);
        rope.rebalance_path(&path, found.leaf);
        stop = leaf_start + from;
    }
}

/// The lines changed since the last call, in the lines of the current text; null when none.
pub fn take_dirty(rope: *Rope) ?LineRange {
    const range = rope.dirty_lines() orelse return null;
    rope.dirty_from_line = CLEAN;
    rope.dirty_to_line = 0;
    return range;
}

pub fn dirty_lines(rope: *const Rope) ?LineRange {
    if (rope.dirty_from_line == CLEAN) return null;
    assert(rope.dirty_from_line <= rope.dirty_to_line);
    return .{ .from = rope.dirty_from_line, .to = rope.dirty_to_line };
}

/// Checks every summary, fill and depth; for tests and debug builds.
pub fn check(rope: *const Rope) CheckError!void {
    const Entry = struct { index: NodeIndex, level: u32 };
    var stack: [DEPTH_MAX * BRANCH_CHILDREN_MAX]Entry = undefined;
    var len: u32 = 1;
    stack[0] = .{ .index = rope.root, .level = 0 };
    while (len > 0) {
        len -= 1;
        const entry = stack[len];
        const current = rope.node_const(entry.index);
        const is_root = entry.index == rope.root;
        switch (current.body) {
            .leaf => |*leaf| {
                if (entry.level != rope.height) return error.Corrupt;
                if (!is_root and leaf.len < CHUNK_BYTES_MIN) return error.Corrupt;
                if (!std.unicode.utf8ValidateSlice(leaf.text())) return error.Corrupt;
                if (!std.meta.eql(current.summary, Summary.of(leaf.text()))) return error.Corrupt;
            },
            .branch => |*branch| {
                if (entry.level >= rope.height) return error.Corrupt;
                if (branch.len < 2 and is_root) return error.Corrupt;
                if (branch.len < BRANCH_CHILDREN_MIN and !is_root) return error.Corrupt;
                var total: Summary = .{};
                for (branch.items()) |child| {
                    total.add(rope.node_const(child).summary);
                    if (len == stack.len) return error.Corrupt;
                    stack[len] = .{ .index = child, .level = entry.level + 1 };
                    len += 1;
                }
                if (!std.meta.eql(current.summary, total)) return error.Corrupt;
            },
            .free => return error.Corrupt,
        }
    }
}

fn is_continuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

fn count_newlines(text: []const u8) u32 {
    return @intCast(std.mem.countScalar(u8, text, '\n'));
}

/// A cut near the middle of `text`, at a codepoint boundary.
fn split_point(text: []const u8) u32 {
    assert(text.len >= 2);
    var at: u32 = @intCast(text.len / 2);
    for (0..3) |_| {
        if (!is_continuation(text[at])) break;
        at += 1;
    }
    assert(at > 0 and at < text.len);
    assert(!is_continuation(text[at]));
    return at;
}

fn node(rope: *Rope, index: NodeIndex) *Node {
    return &rope.nodes.items[index.slot()];
}

fn node_const(rope: *const Rope, index: NodeIndex) *const Node {
    return &rope.nodes.items[index.slot()];
}

fn byte_at(rope: *const Rope, offset: u32) u8 {
    assert(offset < rope.byte_len());
    var path: Path = .{};
    const found = rope.descend(offset, .right, &path);
    const leaf = &rope.node_const(found.leaf).body.leaf;
    assert(found.local < leaf.len);
    return leaf.bytes[found.local];
}

fn descend(rope: *const Rope, offset: u32, bias: Bias, path: *Path) Found {
    assert(offset <= rope.byte_len());
    path.len = 0;
    var index = rope.root;
    var rest = offset;
    for (0..DEPTH_MAX + 1) |_| {
        switch (rope.node_const(index).body) {
            .leaf => |*leaf| {
                assert(rest <= leaf.len);
                return .{ .leaf = index, .local = rest };
            },
            .branch => |*branch| {
                var child: u32 = 0;
                while (child + 1 < branch.len) : (child += 1) {
                    const bytes = rope.node_const(branch.children[child]).summary.bytes;
                    const inside = switch (bias) {
                        .left => rest <= bytes,
                        .right => rest < bytes,
                    };
                    if (inside) break;
                    rest -= bytes;
                }
                path.push(index, child);
                index = branch.children[child];
            },
            .free => unreachable,
        }
    }
    unreachable;
}

/// The byte offset of newline number `ordinal` (1 is the first).
fn newline_offset(rope: *const Rope, ordinal: u32) u32 {
    assert(ordinal >= 1);
    assert(ordinal <= rope.summary().newlines);
    var index = rope.root;
    var rest = ordinal;
    var base: u32 = 0;
    for (0..DEPTH_MAX + 1) |_| {
        switch (rope.node_const(index).body) {
            .leaf => |*leaf| {
                var seen: u32 = 0;
                for (leaf.text(), 0..) |byte, local| {
                    if (byte != '\n') continue;
                    seen += 1;
                    if (seen == rest) return base + @as(u32, @intCast(local));
                }
                unreachable;
            },
            .branch => |*branch| {
                var child: u32 = 0;
                while (child + 1 < branch.len) : (child += 1) {
                    const part = rope.node_const(branch.children[child]).summary;
                    if (rest <= part.newlines) break;
                    rest -= part.newlines;
                    base += part.bytes;
                }
                index = branch.children[child];
            },
            .free => unreachable,
        }
    }
    unreachable;
}

/// The leaf after the one `path` ends at; `path` moves to it.
fn next_leaf(rope: *const Rope, path: *Path) NodeIndex {
    while (path.len > 0) {
        const step = &path.steps[path.len - 1];
        const branch = &rope.node_const(step.node).body.branch;
        if (step.child + 1 < branch.len) {
            step.child += 1;
            var index = branch.children[step.child];
            for (0..DEPTH_MAX + 1) |_| {
                switch (rope.node_const(index).body) {
                    .leaf => return index,
                    .branch => |*below| {
                        path.push(index, 0);
                        index = below.children[0];
                    },
                    .free => unreachable,
                }
            }
            unreachable;
        }
        path.len -= 1;
    }
    unreachable;
}

fn alloc_node(rope: *Rope, body: Body) NodeIndex {
    if (rope.free_head != .none) {
        const index = rope.free_head;
        rope.free_head = rope.node(index).body.free;
        rope.node(index).* = .{ .body = body };
        return index;
    }
    const index: NodeIndex = .of(@intCast(rope.nodes.items.len));
    rope.nodes.appendAssumeCapacity(.{ .body = body });
    return index;
}

fn free_node(rope: *Rope, index: NodeIndex) void {
    assert(index != rope.root);
    rope.node(index).* = .{ .body = .{ .free = rope.free_head } };
    rope.free_head = index;
}

fn refresh(rope: *Rope, index: NodeIndex) void {
    const current = rope.node(index);
    switch (current.body) {
        .leaf => |*leaf| current.summary = .of(leaf.text()),
        .branch => |*branch| {
            var total: Summary = .{};
            for (branch.items()) |child| total.add(rope.node_const(child).summary);
            current.summary = total;
        },
        .free => unreachable,
    }
}

/// Puts one piece at `offset`; the caller reserved `height + 2` nodes.
fn insert_piece(rope: *Rope, offset: u32, piece: []const u8) void {
    assert(piece.len > 0);
    assert(piece.len <= PIECE_BYTES_MAX);
    var path: Path = .{};
    const found = rope.descend(offset, .left, &path);
    const leaf = &rope.node(found.leaf).body.leaf;
    const len: u32 = leaf.len;
    const local = found.local;
    const piece_len: u32 = @intCast(piece.len);
    const total = len + piece_len;
    if (total <= CHUNK_BYTES_MAX) {
        @memmove(leaf.bytes[local + piece_len .. total], leaf.bytes[local..len]);
        @memcpy(leaf.bytes[local..][0..piece_len], piece);
        leaf.len = @intCast(total);
        rope.refresh(found.leaf);
        var level = path.len;
        while (level > 0) {
            level -= 1;
            rope.refresh(path.steps[level].node);
        }
        return;
    }
    var joined: [2 * CHUNK_BYTES_MAX]u8 = undefined;
    @memcpy(joined[0..local], leaf.bytes[0..local]);
    @memcpy(joined[local..][0..piece_len], piece);
    @memcpy(joined[local + piece_len .. total], leaf.bytes[local..len]);
    const cut = split_point(joined[0..total]);
    assert(cut <= CHUNK_BYTES_MAX and total - cut <= CHUNK_BYTES_MAX);
    @memcpy(leaf.bytes[0..cut], joined[0..cut]);
    leaf.len = @intCast(cut);
    var right: Leaf = .{ .len = @intCast(total - cut) };
    @memcpy(right.bytes[0..right.len], joined[cut..total]);
    const right_index = rope.alloc_node(.{ .leaf = right });
    rope.refresh(found.leaf);
    rope.refresh(right_index);
    rope.push_up(&path, right_index);
}

/// Puts the new right sibling `first` after the path child at each level up, splitting full
/// branches, and grows a new root when the old one split.
fn push_up(rope: *Rope, path: *const Path, first: NodeIndex) void {
    var carry = first;
    var level = path.len;
    while (level > 0) {
        level -= 1;
        const step = path.steps[level];
        if (carry != .none) carry = rope.insert_child(step.node, step.child + 1, carry);
        rope.refresh(step.node);
    }
    if (carry == .none) return;
    var branch: Branch = .{ .len = 2 };
    branch.children[0] = rope.root;
    branch.children[1] = carry;
    const new_root = rope.alloc_node(.{ .branch = branch });
    rope.root = new_root;
    rope.height += 1;
    assert(rope.height < DEPTH_MAX);
    rope.refresh(new_root);
}

/// Inserts `child` at `position`; a full branch splits and the new right half is returned.
fn insert_child(rope: *Rope, parent: NodeIndex, position: u32, child: NodeIndex) NodeIndex {
    const branch = &rope.node(parent).body.branch;
    if (branch.len < BRANCH_CHILDREN_MAX) {
        branch.insert_at(position, child);
        return .none;
    }
    var all: [BRANCH_CHILDREN_MAX + 1]NodeIndex = undefined;
    @memcpy(all[0..position], branch.children[0..position]);
    all[position] = child;
    @memcpy(all[position + 1 ..], branch.children[position..BRANCH_CHILDREN_MAX]);
    const keep = (BRANCH_CHILDREN_MAX + 1) / 2;
    @memcpy(branch.children[0..keep], all[0..keep]);
    branch.len = keep;
    var right: Branch = .{ .len = BRANCH_CHILDREN_MAX + 1 - keep };
    @memcpy(right.children[0..right.len], all[keep..]);
    const right_index = rope.alloc_node(.{ .branch = right });
    rope.refresh(right_index);
    return right_index;
}

fn remove_bytes(rope: *Rope, index: NodeIndex, from: u32, to: u32) void {
    const leaf = &rope.node(index).body.leaf;
    assert(from < to);
    assert(to <= leaf.len);
    const len: u32 = leaf.len;
    @memmove(leaf.bytes[from .. len - (to - from)], leaf.bytes[to..len]);
    leaf.len = @intCast(len - (to - from));
    rope.refresh(index);
}

/// Fixes a short node at each level from `start` up, refreshes the summaries on the path and
/// drops a root with one child.
fn rebalance_path(rope: *Rope, path: *const Path, start: NodeIndex) void {
    var child = start;
    var level = path.len;
    while (level > 0) {
        level -= 1;
        const step = path.steps[level];
        if (rope.underflows(child)) rope.rebalance(step.node, step.child);
        rope.refresh(step.node);
        child = step.node;
    }
    for (0..DEPTH_MAX) |_| {
        const branch = switch (rope.node(rope.root).body) {
            .branch => |*branch| branch,
            .leaf => break,
            .free => unreachable,
        };
        if (branch.len > 1) break;
        const old = rope.root;
        rope.root = branch.children[0];
        rope.free_node(old);
        rope.height -= 1;
    }
}

fn underflows(rope: *const Rope, index: NodeIndex) bool {
    return switch (rope.node_const(index).body) {
        .leaf => |*leaf| leaf.len < CHUNK_BYTES_MIN,
        .branch => |*branch| branch.len < BRANCH_CHILDREN_MIN,
        .free => unreachable,
    };
}

/// Merges child `position` of `parent` with a neighbor, or shares their content evenly.
fn rebalance(rope: *Rope, parent: NodeIndex, position: u32) void {
    const branch = &rope.node(parent).body.branch;
    assert(branch.len >= 2);
    const left_position = if (position > 0) position - 1 else position;
    const left = branch.children[left_position];
    const right = branch.children[left_position + 1];
    const merged = switch (rope.node(left).body) {
        .leaf => rope.balance_leaves(left, right),
        .branch => rope.balance_branches(left, right),
        .free => unreachable,
    };
    if (!merged) return;
    branch.remove_at(left_position + 1);
    rope.free_node(right);
}

/// Moves all of `right` into `left` when it fits (true), else splits the bytes evenly.
fn balance_leaves(rope: *Rope, left: NodeIndex, right: NodeIndex) bool {
    const a = &rope.node(left).body.leaf;
    const b = &rope.node(right).body.leaf;
    const total: u32 = @as(u32, a.len) + b.len;
    if (total <= CHUNK_BYTES_MAX) {
        @memcpy(a.bytes[a.len..total], b.text());
        a.len = @intCast(total);
        rope.refresh(left);
        return true;
    }
    var joined: [2 * CHUNK_BYTES_MAX]u8 = undefined;
    @memcpy(joined[0..a.len], a.text());
    @memcpy(joined[a.len..total], b.text());
    const cut = split_point(joined[0..total]);
    @memcpy(a.bytes[0..cut], joined[0..cut]);
    a.len = @intCast(cut);
    b.len = @intCast(total - cut);
    @memcpy(b.bytes[0..b.len], joined[cut..total]);
    rope.refresh(left);
    rope.refresh(right);
    return false;
}

/// Moves all children of `right` into `left` when they fit (true), else splits them evenly.
fn balance_branches(rope: *Rope, left: NodeIndex, right: NodeIndex) bool {
    const a = &rope.node(left).body.branch;
    const b = &rope.node(right).body.branch;
    const total: u32 = @as(u32, a.len) + b.len;
    if (total <= BRANCH_CHILDREN_MAX) {
        @memcpy(a.children[a.len..total], b.items());
        a.len = @intCast(total);
        rope.refresh(left);
        return true;
    }
    var all: [2 * BRANCH_CHILDREN_MAX]NodeIndex = undefined;
    @memcpy(all[0..a.len], a.items());
    @memcpy(all[a.len..total], b.items());
    const cut = total / 2;
    @memcpy(a.children[0..cut], all[0..cut]);
    a.len = @intCast(cut);
    b.len = @intCast(total - cut);
    @memcpy(b.children[0..b.len], all[cut..total]);
    rope.refresh(left);
    rope.refresh(right);
    return false;
}

/// Widens the dirty range by lines `from` to `to` of an edit that moved later lines by `delta`.
fn mark_dirty(rope: *Rope, from: u32, to: u32, delta: i64) void {
    assert(from <= to);
    const last = rope.line_count() - 1;
    if (rope.dirty_from_line == CLEAN) {
        rope.dirty_from_line = @min(from, last);
        rope.dirty_to_line = @min(to, last);
        return;
    }
    var old_to: i64 = rope.dirty_to_line;
    if (old_to > from) old_to = @max(@as(i64, from), old_to + delta);
    const widened: u32 = @intCast(@max(@as(i64, to), old_to));
    rope.dirty_from_line = @min(@min(rope.dirty_from_line, from), last);
    rope.dirty_to_line = @min(widened, last);
    assert(rope.dirty_from_line <= rope.dirty_to_line);
}

const testing = std.testing;

fn expect_same(rope: *const Rope, oracle: []const u8, scratch: []u8) !void {
    try testing.expectEqual(oracle.len, rope.byte_len());
    try testing.expectEqualStrings(oracle, try rope.slice_into(0, rope.byte_len(), scratch));
    try testing.expectEqual(count_newlines(oracle) + 1, rope.line_count());
    try rope.check();
}

test "titan: rope holds 12000 lines with shallow depth and finds each line" {
    const gpa = testing.allocator;
    var oracle: std.ArrayList(u8) = .empty;
    defer oracle.deinit(gpa);
    var rope: Rope = try .init(gpa);
    defer rope.deinit(gpa);
    const lines_total: u32 = 12_000;
    var line_buffer: [64]u8 = undefined;
    for (0..lines_total) |index| {
        const line = try std.mem.print(&line_buffer, "line {d} = value;\n", .{index});
        try rope.insert(gpa, rope.byte_len(), line);
        try oracle.appendSlice(gpa, line);
    }
    try testing.expectEqual(lines_total + 1, rope.line_count());
    try testing.expect(rope.depth() <= 6);
    const scratch = try gpa.alloc(u8, oracle.items.len);
    defer gpa.free(scratch);
    try expect_same(&rope, oracle.items, scratch);
    var start: u32 = 0;
    for (0..lines_total) |index| {
        const line: u32 = @intCast(index);
        const range = try rope.line_byte_range(line);
        try testing.expectEqual(start, range.start);
        try testing.expectEqual(line, try rope.line_of_byte(range.start));
        try testing.expectEqual(line, try rope.line_of_byte(range.end));
        start = range.end + 1;
    }
    try testing.expectEqual(rope.byte_len(), start);
    try testing.expectError(error.OutOfBounds, rope.line_byte_range(lines_total + 1));
}

test "titan: rope random edits match a flat string" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5eed_0f_7e47);
    const random = prng.random();
    var oracle: std.ArrayList(u8) = .empty;
    defer oracle.deinit(gpa);
    var rope: Rope = try .init(gpa);
    defer rope.deinit(gpa);
    var long: [300]u8 = @splat('z');
    long[120] = '\n';
    const pieces = [_][]const u8{ "a", "line\n", "日本", "\n\n", "αβγ δ", "x", &long };
    var scratch: [16 * 1024]u8 = undefined;
    for (0..3000) |step| {
        const len = rope.byte_len();
        const grow = len < 64 or (len < 12_000 and random.boolean());
        if (grow) {
            var offset = random.uintAtMost(u32, len);
            while (!rope.is_char_boundary(offset)) offset -= 1;
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            try rope.insert(gpa, offset, piece);
            try oracle.insertSlice(gpa, offset, piece);
        } else {
            var from = random.uintAtMost(u32, len);
            var to = from + random.uintAtMost(u32, @min(400, len - from));
            while (!rope.is_char_boundary(from)) from -= 1;
            while (!rope.is_char_boundary(to)) to -= 1;
            try rope.delete(from, to);
            oracle.replaceRangeAssumeCapacity(from, to - from, &.{});
        }
        if (step % 50 == 0) try expect_same(&rope, oracle.items, &scratch);
    }
    try expect_same(&rope, oracle.items, &scratch);
}

test "titan: rope rejects offsets inside a codepoint and invalid UTF-8" {
    const gpa = testing.allocator;
    // Bytes: a 0, é 1..3, 日 3..6, newline 6.
    var rope: Rope = try .from_text(gpa, "aé日\n");
    defer rope.deinit(gpa);
    const version = rope.version;
    try testing.expectError(error.NotCharBoundary, rope.insert(gpa, 2, "x"));
    try testing.expectError(error.NotCharBoundary, rope.delete(0, 4));
    try testing.expectError(error.InvalidUtf8, rope.insert(gpa, 1, "\xff"));
    try testing.expectError(error.InvalidUtf8, rope.insert(gpa, 1, "\xe6\x97"));
    try testing.expectError(error.OutOfBounds, rope.insert(gpa, 99, "x"));
    try testing.expectError(error.InvalidRange, rope.delete(3, 1));
    var small: [4]u8 = undefined;
    try testing.expectError(error.NotCharBoundary, rope.slice_into(0, 2, &small));
    try testing.expectError(error.BufferTooSmall, rope.slice_into(0, 7, &small));
    try testing.expect(!rope.is_char_boundary(4));
    try testing.expectEqual(6, rope.next_boundary(3));
    try testing.expectEqual(3, rope.prev_boundary(6));
    try testing.expectEqual(version, rope.version);
    var out: [16]u8 = undefined;
    try expect_same(&rope, "aé日\n", &out);
}

test "titan: rope tracks the dirty lines and the version of each edit" {
    const gpa = testing.allocator;
    var rope: Rope = try .from_text(gpa, "a\nb\nc\nd\ne\n");
    defer rope.deinit(gpa);
    _ = rope.take_dirty();
    try testing.expectEqual(null, rope.dirty_lines());
    const version = rope.version;
    try rope.insert(gpa, 2, "x");
    try testing.expectEqual(version + 1, rope.version);
    try testing.expectEqual(LineRange{ .from = 1, .to = 1 }, rope.dirty_lines().?);
    // Offset 7 starts line 3 ("d"): the new newline makes lines 3 and 4 dirty.
    try rope.insert(gpa, 7, "y\nz");
    try testing.expectEqual(LineRange{ .from = 1, .to = 4 }, rope.take_dirty().?);
    try testing.expectEqual(null, rope.take_dirty());
    try rope.delete(0, 2);
    try testing.expectEqual(LineRange{ .from = 0, .to = 0 }, rope.take_dirty().?);
    try testing.expectEqual(version + 3, rope.version);
}

fn insert_all(gpa: Allocator) !void {
    var rope: Rope = try .init(gpa);
    defer rope.deinit(gpa);
    var piece: [600]u8 = @splat('q');
    piece[100] = '\n';
    piece[450] = '\n';
    for (0..8) |_| {
        const before = rope.byte_len();
        const version = rope.version;
        const dirty = rope.dirty_lines();
        rope.insert(gpa, before / 2, &piece) catch |err| {
            try testing.expectEqual(before, rope.byte_len());
            try testing.expectEqual(version, rope.version);
            try testing.expectEqual(dirty, rope.dirty_lines());
            try rope.check();
            return err;
        };
    }
}

test "titan: rope insert leaves the text unchanged when memory runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, insert_all, .{});
}
