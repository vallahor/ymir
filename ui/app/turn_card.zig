//! The card at the end of a turn that changed files: `N changed files +A -D`, Open diff, and
//! the folder tree of the changes. A turn with more than `OPEN_ROWS` top rows starts closed;
//! a folder starts closed. The files come from the turn's recorded patches
//! (`diff.recorded_turn_files`), the tree from their paths.
//! Reference: src/gui/app_turn_card.odin and src/diff/diff.odin:294-382 (tree) at a0301b53d.
const std = @import("std");
const ymir_client = @import("ymir_client");

const changes = ymir_client.diff;
const timeline_file = ymir_client.timeline;
const Timeline = timeline_file.Timeline;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// Logical px of a tree row.
pub const ROW: f32 = 24;
/// More top rows than this: the card starts closed.
pub const OPEN_ROWS = 6;
/// The state key of the card itself: no path holds a NUL, so no folder shares it.
pub const BODY = "\x00body";
/// The most files a card lists, as the diff view.
pub const FILES_MAX = 256;
/// One node per file and at most one folder per file and path segment.
const NODES_MAX = FILES_MAX * 64;

pub const Node = struct {
    /// A folder chain is one name: "tests/web".
    name: []const u8,
    /// The folder (without a trailing `/`) or the file.
    path: []const u8,
    depth: u32,
    is_dir: bool,
    add: u32 = 0,
    del: u32 = 0,
};

pub const Card = struct {
    turn: []const u8,
    /// The turn's number: 1 is the first turn of the timeline (`diff.changed_turns`).
    number: u32,
    files: u32,
    nodes: []const Node,
    roots: u32,
    add: u32,
    del: u32,
};

pub const Error = Allocator.Error || error{TooManyNodes};

/// The turn that has not ended; "" when none runs. `live`: the session runs, though its
/// timeline may name no turn (a worker run read from its run folder): its last turn runs.
pub fn running_turn(timeline: *const Timeline, live: bool) []const u8 {
    if (timeline.turn.len > 0) {
        return if (timeline.busy()) timeline.text(timeline.turn) else "";
    }
    if (!live and !timeline.busy()) return "";
    var at = timeline.row_count();
    while (at > 0) {
        at -= 1;
        const turn = timeline.row(at).turn;
        if (turn.len > 0) return turn;
    }
    return "";
}

/// The first row of the last turn and the rows with no turn among and after its rows: the
/// rows whose card can change when that turn ends.
pub fn last_turn_start(timeline: *const Timeline, count: u32) u32 {
    assert(count <= timeline.row_count());
    var turn: []const u8 = "";
    var at = count;
    while (at > 0) {
        const other = timeline.row(at - 1).turn;
        if (other.len > 0) {
            if (turn.len == 0) turn = other else if (!std.mem.eql(u8, other, turn)) break;
        }
        at -= 1;
    }
    return at;
}

/// Whether row `index` is the last row of a turn that ended and recorded a change. `running`:
/// the turn that has not ended (`running_turn`).
pub fn ends_turn(timeline: *const Timeline, index: u32, running: []const u8) bool {
    assert(index < timeline.row_count());
    const row = timeline.row(index);
    if (row.turn.len == 0) return false;
    if (index + 1 < timeline.row_count()) {
        if (std.mem.eql(u8, timeline.row(index + 1).turn, row.turn)) return false;
    }
    if (std.mem.eql(u8, row.turn, running)) return false;
    var at = index + 1;
    while (at > 0) {
        at -= 1;
        const other = timeline.row(at);
        if (!std.mem.eql(u8, other.turn, row.turn)) break;
        if (changes.records_change(other)) return true;
    }
    return false;
}

/// The card of the turn that row `index` ends; null: its changes do not fit the limits.
/// The texts borrow the timeline until its next change and `arena`.
pub fn of(arena: Allocator, timeline: *const Timeline, index: u32, root: []const u8) Error!?Card {
    const turn = timeline.row(index).turn;
    assert(turn.len > 0);
    const files = changes.recorded_turn_files(arena, timeline, root, FILES_MAX, turn) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPatch, error.TooManyFiles => return null,
        };
    if (files.len == 0) return null;
    const nodes = try tree(arena, files);
    var card: Card = .{
        .turn = turn,
        .number = number_of(timeline, index),
        .files = @intCast(files.len),
        .nodes = nodes,
        .roots = 0,
        .add = 0,
        .del = 0,
    };
    for (files) |file| {
        card.add += file.add;
        card.del += file.del;
    }
    for (nodes) |node| card.roots += @intFromBool(node.depth == 0);
    return card;
}

/// The number `diff.changed_turns` gives the turn of row `index`.
fn number_of(timeline: *const Timeline, index: u32) u32 {
    var number: u32 = 0;
    var current: []const u8 = "";
    for (0..@as(usize, index) + 1) |at| {
        const turn = timeline.row(@intCast(at)).turn;
        if (turn.len == 0 or std.mem.eql(u8, turn, current)) continue;
        number += 1;
        current = turn;
    }
    return number;
}

/// The state key of `path` in the card of `turn`.
pub fn key(turn: []const u8, path: []const u8) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(turn);
    hasher.update(&.{0});
    hasher.update(path);
    return hasher.final();
}

/// The end of the folder name that starts at `from`; null: `path[from..]` is a file name.
fn segment_end(path: []const u8, from: usize) ?usize {
    if (from > path.len) return null;
    const slash = std.mem.findScalar(u8, path[from..], '/') orelse return null;
    return from + slash;
}

const Task = struct {
    files: []const u32,
    start: usize,
    /// A folder: the end of its name; null: the files of a folder.
    end: ?usize,
    depth: u32,
};

/// The folder tree of `files`, depth first: folders first, then files, each by name. A folder
/// with a single folder inside and no files is one node with it.
pub fn tree(arena: Allocator, files: []const changes.FileInput) Error![]const Node {
    var out: std.ArrayList(Node) = .empty;
    var stack: std.ArrayList(Task) = .empty;
    const all = try arena.alloc(u32, files.len);
    for (all, 0..) |*index, i| index.* = @intCast(i);
    try expand(arena, &stack, files, all, 0, 0);
    for (0..NODES_MAX) |_| {
        const task = stack.pop() orelse return out.items;
        if (task.end) |end| {
            const first = files[task.files[0]].path;
            var node: Node = .{
                .name = first[task.start..end],
                .path = first[0..end],
                .depth = task.depth,
                .is_dir = true,
            };
            for (task.files) |i| {
                node.add += files[i].add;
                node.del += files[i].del;
            }
            try out.append(arena, node);
            try expand(arena, &stack, files, task.files, end + 1, task.depth + 1);
        } else for (task.files) |i| {
            const file = files[i];
            try out.append(arena, .{
                .name = file.path[task.start..],
                .path = file.path,
                .depth = task.depth,
                .is_dir = false,
                .add = file.add,
                .del = file.del,
            });
        }
    }
    return error.TooManyNodes;
}

/// Pushes the tasks of a folder's contents at `start`: its folders, then its files.
fn expand(
    arena: Allocator,
    stack: *std.ArrayList(Task),
    files: []const changes.FileInput,
    indices: []const u32,
    start: usize,
    depth: u32,
) Error!void {
    const Group = struct { name: []const u8, files: std.ArrayList(u32) = .empty };
    var groups: std.ArrayList(Group) = .empty;
    var direct: std.ArrayList(u32) = .empty;
    for (indices) |i| {
        const path = files[i].path;
        var found = segment_end(path, start);
        // A leading "/" belongs to the name: "/etc", not an empty folder.
        if (found == start) found = segment_end(path, start + 1);
        const end = found orelse {
            try direct.append(arena, i);
            continue;
        };
        const name = path[start..end];
        const group = for (groups.items) |*group| {
            if (std.mem.eql(u8, group.name, name)) break group;
        } else group: {
            try groups.append(arena, .{ .name = name });
            break :group &groups.items[groups.items.len - 1];
        };
        try group.files.append(arena, i);
    }
    const ByName = struct {
        fn group_less(_: void, a: Group, b: Group) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };
    std.mem.sort(Group, groups.items, {}, ByName.group_less);
    const Direct = struct {
        files: []const changes.FileInput,
        start: usize,
        fn less(context: @This(), a: u32, b: u32) bool {
            const names = context.files;
            const from = context.start;
            return std.mem.lessThan(u8, names[a].path[from..], names[b].path[from..]);
        }
    };
    std.mem.sort(u32, direct.items, Direct{ .files = files, .start = start }, Direct.less);
    if (direct.items.len > 0) {
        const files_task: Task = .{
            .files = direct.items,
            .start = start,
            .end = null,
            .depth = depth,
        };
        try stack.append(arena, files_task);
    }
    var at = groups.items.len;
    while (at > 0) {
        at -= 1;
        const group = groups.items[at];
        const members = group.files.items;
        const first = files[members[0]].path;
        var end = start + group.name.len;
        // Extend while every file is in one deeper folder; each step passes a slash.
        while (segment_end(first, end + 1)) |next| {
            const same = for (members) |i| {
                const path = files[i].path;
                const other = segment_end(path, end + 1) orelse break false;
                if (other != next) break false;
                if (!std.mem.eql(u8, path[end + 1 .. next], first[end + 1 .. next])) break false;
            } else true;
            if (!same) break;
            end = next;
        }
        try stack.append(arena, .{ .files = members, .start = start, .end = end, .depth = depth });
    }
}

// reference: src/diff/diff.odin:303-311 (folders first, then files, each by name; a chain of
// single folders is one node)
test "turn card: the tree puts folders first and merges a folder chain" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const files = [_]changes.FileInput{
        .{ .path = "z.txt", .add = 1 },
        .{ .path = "tests/web/b.js", .add = 2, .del = 1 },
        .{ .path = "tests/web/a.js", .del = 3 },
        .{ .path = "src/x.zig", .add = 4 },
        .{ .path = "src/lib/y.zig", .add = 5 },
    };
    const nodes = try tree(arena_state.allocator(), &files);
    const expected = [_]struct { []const u8, u32, bool, u32, u32 }{
        .{ "src", 0, true, 9, 0 },
        .{ "lib", 1, true, 5, 0 },
        .{ "y.zig", 2, false, 5, 0 },
        .{ "x.zig", 1, false, 4, 0 },
        .{ "tests/web", 0, true, 2, 4 },
        .{ "a.js", 1, false, 0, 3 },
        .{ "b.js", 1, false, 2, 1 },
        .{ "z.txt", 0, false, 1, 0 },
    };
    try std.testing.expectEqual(expected.len, nodes.len);
    for (expected, nodes) |want, node| {
        try std.testing.expectEqualStrings(want[0], node.name);
        try std.testing.expectEqual(want[1], node.depth);
        try std.testing.expectEqual(want[2], node.is_dir);
        try std.testing.expectEqual(want[3], node.add);
        try std.testing.expectEqual(want[4], node.del);
    }
    try std.testing.expectEqualStrings("tests/web", nodes[4].path);
}
