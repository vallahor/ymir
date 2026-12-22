//! The folder rows derived from a bounded list of relative file paths.
const Tree = @This();
const std = @import("std");

/// The paths of one full `x-ymir/files/find` reply (FIND_LIMIT_MAX of the server's runner).
pub const FILES_MAX: u32 = 500;
pub const DEPTH_MAX = 16;
pub const NODES_MAX = FILES_MAX * (DEPTH_MAX + 1);
pub const File = enum(u32) { _ };
pub const Id = enum(u32) { _ };

const Kind = union(enum) { folder: bool, file };

pub const Node = struct {
    file: File,
    start: u16,
    end: u16,
    parent: ?Id,
    depth: u8,
    kind: Kind,
};

files: [NODES_MAX]File = undefined,
starts: [NODES_MAX]u16 = undefined,
ends: [NODES_MAX]u16 = undefined,
parents: [NODES_MAX]?Id = undefined,
depths: [NODES_MAX]u8 = undefined,
kinds: [NODES_MAX]Kind = undefined,
order: [NODES_MAX]Id = undefined,
count: u16 = 0,

pub fn at(tree: *const Tree, id: Id) Node {
    std.debug.assert(@backingInt(id) < tree.count);
    const i = @backingInt(id);
    return .{
        .file = tree.files[i],
        .start = tree.starts[i],
        .end = tree.ends[i],
        .parent = tree.parents[i],
        .depth = tree.depths[i],
        .kind = tree.kinds[i],
    };
}

pub fn folder(tree: *Tree, id: Id, open: bool) void {
    std.debug.assert(@backingInt(id) < tree.count);
    std.debug.assert(tree.kinds[@backingInt(id)] == .folder);
    tree.kinds[@backingInt(id)] = .{ .folder = open };
}

pub fn populate(tree: *Tree, bytes: []const u8, ends: []const u32) bool {
    std.debug.assert(ends.len > 0);
    std.debug.assert(ends.len - 1 <= FILES_MAX);
    std.debug.assert(bytes.len <= std.math.maxInt(u16));
    tree.count = 0;
    for (ends[0 .. ends.len - 1], ends[1..], 0..) |first, last, i| {
        const file: File = @fromBackingInt(@as(u32, @intCast(i)));
        var parent: ?Id = null;
        var start = first;
        var depth: u8 = 0;
        const path = bytes[first..last];
        if (path.len == 0 or std.mem.countScalar(u8, path, '/') > DEPTH_MAX) return false;
        for (path, first..) |byte, end| {
            if (byte != '/') continue;
            const existing = tree.find_folder(bytes, parent, bytes[start..end]);
            parent = existing orelse tree.append(.{
                .file = file,
                .start = @intCast(start),
                .end = @intCast(end),
                .parent = parent,
                .depth = depth,
                .kind = .{ .folder = false },
            });
            start = @intCast(end + 1);
            depth += 1;
        }
        _ = tree.append(.{
            .file = file,
            .start = @intCast(start),
            .end = @intCast(last),
            .parent = parent,
            .depth = depth,
            .kind = .file,
        });
    }
    for (tree.order[0..tree.count], 0..) |*id, i| id.* = @fromBackingInt(@as(u32, @intCast(i)));
    std.mem.sort(Id, tree.order[0..tree.count], Sort{ .tree = tree, .bytes = bytes }, Sort.less);
    return true;
}

fn append(tree: *Tree, node: Node) Id {
    std.debug.assert(tree.count < NODES_MAX);
    const id: Id = @fromBackingInt(@as(u32, tree.count));
    const i = tree.count;
    tree.files[i] = node.file;
    tree.starts[i] = node.start;
    tree.ends[i] = node.end;
    tree.parents[i] = node.parent;
    tree.depths[i] = node.depth;
    tree.kinds[i] = node.kind;
    tree.count += 1;
    return id;
}

fn find_folder(tree: *const Tree, bytes: []const u8, parent: ?Id, name: []const u8) ?Id {
    for (0..tree.count) |i| {
        const id: Id = @fromBackingInt(@as(u32, @intCast(i)));
        const node = tree.at(id);
        if (node.kind != .folder or node.parent != parent) continue;
        if (!std.mem.eql(u8, name, bytes[node.start..node.end])) continue;
        return id;
    }
    return null;
}

const Sort = struct {
    tree: *const Tree,
    bytes: []const u8,

    fn less(sort: Sort, left: Id, right: Id) bool {
        var a = left;
        var b = right;
        const depth_a = sort.tree.at(a).depth;
        const depth_b = sort.tree.at(b).depth;
        for (0..depth_a -| depth_b) |_| a = sort.tree.at(a).parent.?;
        for (0..depth_b -| depth_a) |_| b = sort.tree.at(b).parent.?;
        if (a == b) return depth_a < depth_b;
        for (0..DEPTH_MAX) |_| {
            const pa = sort.tree.at(a).parent;
            const pb = sort.tree.at(b).parent;
            if (pa == pb) break;
            a = pa.?;
            b = pb.?;
        }
        const x = sort.tree.at(a);
        const y = sort.tree.at(b);
        std.debug.assert(x.parent == y.parent);
        if (x.kind == .folder and y.kind == .file) return true;
        if (x.kind == .file and y.kind == .folder) return false;
        return std.mem.order(u8, sort.bytes[x.start..x.end], sort.bytes[y.start..y.end]) == .lt;
    }
};

/// Folder order is retained when a file opens. The filter does not change that order.
pub fn visible(tree: *const Tree, buffer: *[NODES_MAX]Id) []const Id {
    var count: u16 = 0;
    var hidden: ?u8 = null;
    for (tree.order[0..tree.count]) |id| {
        const node = tree.at(id);
        if (hidden) |depth| {
            if (node.depth > depth) continue;
            hidden = null;
        }
        buffer[count] = id;
        count += 1;
        if (node.kind == .folder and !node.kind.folder) hidden = node.depth;
    }
    return buffer[0..count];
}
