//! Builds a `CodeIr` buffer. A frontend adds nodes in any order with their byte ranges; `finish`
//! sorts them into pre-order, derives `parent` and `subtree_end` from the ranges, and writes the
//! sections, the zone map, the name filter and the checksums. `finish` does not change the
//! builder, so a caller may finish again with patches.
//!
//! The data words of each tag:
//! - file: `a` = extra index of the file record (patches, then the emission order of each tag).
//! - def: `sub` = `DefKind`, `a` = end line, `b` = extra index of the def record.
//! - call: `a` = resolved callee string, `b` = import node or `.none`.
//! - ref: `sub` = `RefKind`, `a` = qualifier string.
//! - import: `sub` = `ImportKind`, `name` = target, `a` = alias string.
//! - string: `a` = value string, `b` = end byte.
//! - comment: `sub` = `CommentKind`, `a` = end byte.
//! - binding: `a` = original string, `b` = import node.
//! - alias: `a` = raw string, `b` = resolved string, `flags.is_module`.
//! - typed: `a` = type string, `b` = extra index of the typed record.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const binary_fuse = @import("binary_fuse.zig");
const universal = @import("../syntax/universal.zig");

const Tag = CodeIr.Tag;
const Flags = CodeIr.Flags;
const Data = CodeIr.Data;
const StringId = CodeIr.StringId;
const NodeIndex = CodeIr.NodeIndex;
const ExtraIndex = CodeIr.ExtraIndex;

pub const Error = Allocator.Error || error{TooLarge};

/// One node as a frontend gives it; `end_byte` only shapes the tree and is not stored.
/// In `data`, `call.b` and `binding.b` hold a builder node index (or `.none`).
pub const BuildNode = struct {
    tag: Tag,
    flags: Flags = .{},
    sub: u8 = 0,
    name: StringId = .empty,
    start_byte: u32,
    end_byte: u32,
    data: Data = .{},
};

/// A value that replaces the derived value of one field of one node (builder index).
pub const Patch = struct {
    node: u32,
    field: CodeIr.PatchField,
    value: CodeIr.PatchValue,
    a: u32 = 0,
    b: u32 = 0,
};

pub const Meta = struct {
    frontend: CodeIr.Frontend,
    flags: CodeIr.HeaderFlags = .{},
    schema_hash: u64,
    grammar_hash: u64,
    content: []const u8,
    patches: []const Patch = &.{},
};

/// How a frontend lowers one parsed file into a builder. `context` is the frontend's own state
/// for the one call; nothing keeps it.
pub const FrontendVTable = struct {
    frontend: CodeIr.Frontend,
    lower: *const fn (context: *anyopaque, gpa: Allocator, builder: *Builder) LowerError!void,

    pub const LowerError = Error || error{NotLowered};
};

pub const Builder = struct {
    nodes: std.MultiArrayList(BuildNode) = .empty,
    extra: std.ArrayList(u32) = .empty,
    string_bytes: std.ArrayList(u8) = .empty,
    /// `string_count + 1` entries: string `i` is `string_bytes[offsets[i]..offsets[i + 1]]`.
    string_offsets: std.ArrayList(u32) = .empty,
    string_hashes: std.ArrayList(u64) = .empty,
    string_map: std.HashMapUnmanaged(u32, void, StringContext, 80) = .empty,
    test_ranges: std.ArrayList([2]u32) = .empty,
    open_stack: std.ArrayList(u32) = .empty,

    pub const empty: Builder = .{};

    pub fn deinit(b: *Builder, gpa: Allocator) void {
        b.nodes.deinit(gpa);
        b.extra.deinit(gpa);
        b.string_bytes.deinit(gpa);
        b.string_offsets.deinit(gpa);
        b.string_hashes.deinit(gpa);
        b.string_map.deinit(gpa);
        b.test_ranges.deinit(gpa);
        b.open_stack.deinit(gpa);
        b.* = undefined;
    }

    pub fn node_count(b: *const Builder) u32 {
        return @intCast(b.nodes.len);
    }

    pub fn string(b: *const Builder, id: StringId) []const u8 {
        const index: u32 = @backingInt(id);
        if (index == 0) return "";
        const offsets = b.string_offsets.items;
        return b.string_bytes.items[offsets[index]..offsets[index + 1]];
    }

    /// The id of `bytes`, added on first use; "" is always `.empty`.
    pub fn intern(b: *Builder, gpa: Allocator, bytes: []const u8) Error!StringId {
        if (b.string_offsets.items.len == 0) {
            try b.string_offsets.appendSlice(gpa, &.{ 0, 0 });
            try b.string_hashes.append(gpa, binary_fuse.hash_key(""));
        }
        if (bytes.len == 0) return .empty;
        const count: u32 = @intCast(b.string_hashes.items.len);
        if (count >= CodeIr.STRINGS_MAX) return error.TooLarge;
        if (b.string_bytes.items.len + bytes.len > CodeIr.BUFFER_BYTES_MAX) return error.TooLarge;
        const hash = binary_fuse.hash_key(bytes);
        const adapter: StringAdapter = .{ .builder = b, .key_hash = hash };
        const context: StringContext = .{ .builder = b };
        try b.string_bytes.ensureUnusedCapacity(gpa, bytes.len);
        try b.string_offsets.ensureUnusedCapacity(gpa, 1);
        try b.string_hashes.ensureUnusedCapacity(gpa, 1);
        const entry = try b.string_map.getOrPutContextAdapted(gpa, bytes, adapter, context);
        if (entry.found_existing) return @fromBackingInt(entry.key_ptr.*);
        errdefer comptime unreachable;
        b.string_bytes.appendSliceAssumeCapacity(bytes);
        b.string_offsets.appendAssumeCapacity(@intCast(b.string_bytes.items.len));
        b.string_hashes.appendAssumeCapacity(hash);
        entry.key_ptr.* = count;
        return @fromBackingInt(count);
    }

    /// Adds a node with no children of its own; returns its builder index.
    pub fn leaf(b: *Builder, gpa: Allocator, node: BuildNode) Error!u32 {
        assert(node.start_byte <= node.end_byte);
        // `finish` adds the one file node.
        assert(node.tag != .file);
        if (b.nodes.len + 1 >= CodeIr.NODES_MAX) return error.TooLarge;
        try b.nodes.append(gpa, node);
        return @intCast(b.nodes.len - 1);
    }

    /// Adds a node that later nodes nest in until `close`.
    pub fn open(b: *Builder, gpa: Allocator, node: BuildNode) Error!u32 {
        if (b.open_stack.items.len > 0) {
            const outer = b.open_stack.items[b.open_stack.items.len - 1];
            assert(b.nodes.items(.start_byte)[outer] <= node.start_byte);
        }
        try b.open_stack.ensureUnusedCapacity(gpa, 1);
        const index = try b.leaf(gpa, node);
        b.open_stack.appendAssumeCapacity(index);
        return index;
    }

    pub fn close(b: *Builder, index: u32) void {
        const top = b.open_stack.pop().?;
        assert(top == index);
    }

    pub fn set_data(b: *Builder, index: u32, data: Data) void {
        assert(index < b.nodes.len);
        b.nodes.items(.data)[index] = data;
    }

    pub fn add_extra(b: *Builder, gpa: Allocator, words: []const u32) Error!ExtraIndex {
        if (b.extra.items.len + words.len >= CodeIr.EXTRA_MAX) return error.TooLarge;
        const at: u32 = @intCast(b.extra.items.len);
        try b.extra.appendSlice(gpa, words);
        return .of(at);
    }

    /// Lines `[first, last]` (from 1) that hold tests; `finish` sorts and merges them.
    pub fn mark_test_ranges(b: *Builder, gpa: Allocator, ranges: []const [2]u32) Error!void {
        for (ranges) |range| assert(range[0] <= range[1]);
        try b.test_ranges.appendSlice(gpa, ranges);
    }

    /// Writes the buffer; the caller owns it (`gpa.free`).
    pub fn finish(b: *const Builder, gpa: Allocator, meta: Meta) Error![]align(8) u8 {
        var scratch_state: std.heap.ArenaAllocator = .init(gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        if (meta.content.len > CodeIr.BUFFER_BYTES_MAX) return error.TooLarge;
        const content_len: u32 = @intCast(meta.content.len);
        const built = b.nodes.slice();
        const total: u32 = @intCast(built.len + 1);
        const file_index: u32 = total - 1;

        const starts_in = try scratch.alloc(u32, total);
        const ends_in = try scratch.alloc(u32, total);
        const tags_in = try scratch.alloc(Tag, total);
        for (0..built.len) |i| {
            starts_in[i] = @min(built.items(.start_byte)[i], content_len);
            ends_in[i] = @min(@max(built.items(.end_byte)[i], starts_in[i]), content_len);
            tags_in[i] = built.items(.tag)[i];
        }
        starts_in[file_index] = 0;
        ends_in[file_index] = content_len;
        tags_in[file_index] = .file;

        const order = try scratch.alloc(u32, total);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        const sort_context: SortContext = .{
            .starts = starts_in,
            .ends = ends_in,
            .tags = tags_in,
        };
        std.sort.pdq(u32, order, sort_context, SortContext.less);
        assert(order[0] == file_index);
        const rank = try scratch.alloc(u32, total);
        for (order, 0..) |builder_index, final| rank[builder_index] = @intCast(final);

        const line_starts = try line_starts_of(scratch, meta.content);
        const test_ranges = try merge_ranges(scratch, b.test_ranges.items);
        const strings: Strings = .{
            .offsets = if (b.string_offsets.items.len > 0) b.string_offsets.items else &.{ 0, 0 },
            .bytes = b.string_bytes.items,
            .hashes = if (b.string_hashes.items.len > 0)
                b.string_hashes.items
            else
                &.{binary_fuse.hash_key("")},
        };

        // Nodes in final order.
        const tags = try scratch.alloc(Tag, total);
        const flags = try scratch.alloc(Flags, total);
        const subs = try scratch.alloc(u8, total);
        const names = try scratch.alloc(StringId, total);
        const starts = try scratch.alloc(u32, total);
        const ends = try scratch.alloc(u32, total);
        const parents = try scratch.alloc(NodeIndex, total);
        const subtree_ends = try scratch.alloc(u32, total);
        const datas = try scratch.alloc(Data, total);
        for (order, 0..) |builder_index, final| {
            tags[final] = tags_in[builder_index];
            starts[final] = starts_in[builder_index];
            ends[final] = ends_in[builder_index];
            if (builder_index == file_index) {
                flags[final] = .{};
                subs[final] = 0;
                names[final] = .empty;
                datas[final] = .{};
                continue;
            }
            flags[final] = built.items(.flags)[builder_index];
            subs[final] = built.items(.sub)[builder_index];
            names[final] = built.items(.name)[builder_index];
            assert(@backingInt(names[final]) < strings.hashes.len);
            var data = built.items(.data)[builder_index];
            switch (tags[final]) {
                .call, .binding => if (data.b != @backingInt(NodeIndex.none)) {
                    assert(data.b < built.len);
                    data.b = rank[data.b];
                },
                else => {},
            }
            datas[final] = data;
            const line = line_of(line_starts, starts[final]);
            flags[final].in_test = in_ranges(test_ranges, line);
        }

        try shape_tree(scratch, starts, ends, tags, parents, subtree_ends);

        // Extra: the builder's words, then node 0's record, the patches and the orders.
        var extra: std.ArrayList(u32) = .empty;
        try extra.appendSlice(scratch, b.extra.items);
        const record_at: u32 = @intCast(extra.items.len);
        try extra.appendNTimes(scratch, 0, CodeIr.FILE_RECORD_WORDS);
        datas[0] = .{ .a = record_at, .b = 0 };
        const patch_at: u32 = @intCast(extra.items.len);
        const patch_count = try append_patches(scratch, &extra, meta.patches, rank);
        extra.items[record_at] = patch_at;
        extra.items[record_at + 1] = patch_count;
        for (0..CodeIr.TAG_COUNT) |tag_index| {
            const tag: Tag = @fromBackingInt(@as(u8, @intCast(tag_index)));
            const at: u32 = @intCast(extra.items.len);
            const len = try append_order(scratch, &extra, tag, tags_in, rank, order);
            extra.items[record_at + 2 + 2 * tag_index] = at;
            extra.items[record_at + 3 + 2 * tag_index] = len;
        }
        if (extra.items.len >= CodeIr.EXTRA_MAX) return error.TooLarge;

        var filter: std.ArrayList(u8) = .empty;
        try build_filter(scratch, &filter, strings, tags, names, datas);

        var zone: CodeIr.Zone = .{};
        fill_zone(&zone, line_starts, tags, subs, starts, test_ranges.len > 0, meta.patches);
        const item_hash = item_hash_of(strings, tags, flags, subs, names, parents, datas);

        return write_buffer(gpa, meta, .{
            .tags = tags,
            .flags = flags,
            .subs = subs,
            .names = names,
            .starts = starts,
            .parents = parents,
            .subtree_ends = subtree_ends,
            .datas = datas,
            .extra = extra.items,
            .strings = strings,
            .line_starts = line_starts,
            .test_ranges = test_ranges,
            .filter = filter.items,
            .zone = zone,
            .item_hash = item_hash,
        });
    }
};

const StringContext = struct {
    builder: *const Builder,

    pub fn hash(context: StringContext, id: u32) u64 {
        return context.builder.string_hashes.items[id];
    }

    pub fn eql(_: StringContext, a: u32, b: u32) bool {
        return a == b;
    }
};

const StringAdapter = struct {
    builder: *const Builder,
    key_hash: u64,

    pub fn hash(adapter: StringAdapter, _: []const u8) u64 {
        return adapter.key_hash;
    }

    pub fn eql(adapter: StringAdapter, key: []const u8, id: u32) bool {
        return std.mem.eql(u8, key, adapter.builder.string(@fromBackingInt(id)));
    }
};

const SortContext = struct {
    starts: []const u32,
    ends: []const u32,
    tags: []const Tag,

    /// By start byte, longer range first, then tag, then emission order.
    fn less(context: SortContext, a: u32, b: u32) bool {
        if (context.starts[a] != context.starts[b]) return context.starts[a] < context.starts[b];
        if (context.ends[a] != context.ends[b]) return context.ends[a] > context.ends[b];
        const tag_a: u8 = @backingInt(context.tags[a]);
        const tag_b: u8 = @backingInt(context.tags[b]);
        if (tag_a != tag_b) return tag_a < tag_b;
        return a < b;
    }
};
const Strings = struct {
    offsets: []const u32,
    bytes: []const u8,
    hashes: []const u64,

    fn get(strings: Strings, id: StringId) []const u8 {
        const index: u32 = @backingInt(id);
        return strings.bytes[strings.offsets[index]..strings.offsets[index + 1]];
    }
};

/// The first byte of each line: `[0]` is 0, then the byte after each '\n'.
pub fn line_starts_of(gpa: Allocator, content: []const u8) Allocator.Error![]u32 {
    var starts: std.ArrayList(u32) = .empty;
    errdefer starts.deinit(gpa);
    try starts.append(gpa, 0);
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, content, at, '\n')) |newline| {
        try starts.append(gpa, @intCast(newline + 1));
        at = newline + 1;
    }
    return starts.toOwnedSlice(gpa);
}

fn line_of(line_starts: []const u32, byte: u32) u32 {
    var low: usize = 0;
    var high: usize = line_starts.len;
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (line_starts[middle] <= byte) low = middle else high = middle;
    }
    return @intCast(low + 1);
}

fn in_ranges(ranges: []const [2]u32, line: u32) bool {
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (ranges[middle][1] < line) low = middle + 1 else high = middle;
    }
    return low < ranges.len and ranges[low][0] <= line;
}

fn merge_ranges(scratch: Allocator, input: []const [2]u32) Allocator.Error![]const [2]u32 {
    if (input.len == 0) return &.{};
    const sorted = try scratch.dupe([2]u32, input);
    std.sort.pdq([2]u32, sorted, {}, struct {
        fn less(_: void, a: [2]u32, b: [2]u32) bool {
            return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]);
        }
    }.less);
    var write: usize = 0;
    for (sorted) |range| {
        if (write > 0 and range[0] <= sorted[write - 1][1]) {
            sorted[write - 1][1] = @max(sorted[write - 1][1], range[1]);
            continue;
        }
        sorted[write] = range;
        write += 1;
    }
    return sorted[0..write];
}

/// Pre-order structure from ranges: a node nests in the last open node whose range holds its
/// start; a range that crosses its container's end is cut to it. `parent` is the nearest def.
fn shape_tree(
    scratch: Allocator,
    starts: []const u32,
    ends: []const u32,
    tags: []const Tag,
    parents: []NodeIndex,
    subtree_ends: []u32,
) Allocator.Error!void {
    const total: u32 = @intCast(starts.len);
    assert(total >= 1);
    assert(tags[0] == .file);
    const Open = struct { node: u32, end: u32, def: NodeIndex };
    const stack = try scratch.alloc(Open, total);
    var depth: u32 = 1;
    stack[0] = .{ .node = 0, .end = ends[0], .def = .none };
    parents[0] = .none;
    var final: u32 = 1;
    while (final < total) : (final += 1) {
        while (depth > 1 and stack[depth - 1].end <= starts[final]) {
            depth -= 1;
            subtree_ends[stack[depth].node] = final;
        }
        const top = stack[depth - 1];
        parents[final] = top.def;
        const def: NodeIndex = if (tags[final] == .def) .of(final) else top.def;
        stack[depth] = .{ .node = final, .end = @min(ends[final], top.end), .def = def };
        depth += 1;
    }
    while (depth > 0) {
        depth -= 1;
        subtree_ends[stack[depth].node] = total;
    }
}

fn append_patches(
    scratch: Allocator,
    extra: *std.ArrayList(u32),
    patches: []const Patch,
    rank: []const u32,
) Allocator.Error!u32 {
    if (patches.len == 0) return 0;
    const sorted = try scratch.dupe(Patch, patches);
    for (sorted) |*patch| patch.node = rank[patch.node];
    std.sort.pdq(Patch, sorted, {}, struct {
        fn less(_: void, a: Patch, b: Patch) bool {
            if (a.node != b.node) return a.node < b.node;
            return @backingInt(a.field) < @backingInt(b.field);
        }
    }.less);
    for (sorted, 0..) |patch, i| {
        if (i > 0) assert(sorted[i - 1].node != patch.node or sorted[i - 1].field != patch.field);
        const kind: u32 = @as(u32, @backingInt(patch.field)) |
            (@as(u32, @backingInt(patch.value)) << 8);
        try extra.appendSlice(scratch, &.{ patch.node, kind, patch.a, patch.b });
    }
    return @intCast(sorted.len);
}

/// The emission order of one tag when pre-order differs from it; else nothing (0).
fn append_order(
    scratch: Allocator,
    extra: *std.ArrayList(u32),
    tag: Tag,
    tags_in: []const Tag,
    rank: []const u32,
    order: []const u32,
) Allocator.Error!u32 {
    var last: ?u32 = null;
    var in_order = true;
    for (order) |builder_index| {
        if (tags_in[builder_index] != tag) continue;
        if (last) |previous| {
            if (previous > builder_index) {
                in_order = false;
                break;
            }
        }
        last = builder_index;
    }
    if (in_order) return 0;
    var len: u32 = 0;
    for (tags_in, 0..) |node_tag, builder_index| {
        if (node_tag != tag) continue;
        try extra.append(scratch, rank[builder_index]);
        len += 1;
    }
    return len;
}

fn build_filter(
    scratch: Allocator,
    filter: *std.ArrayList(u8),
    strings: Strings,
    tags: []const Tag,
    names: []const StringId,
    datas: []const Data,
) Allocator.Error!void {
    var keys: std.ArrayList(u64) = .empty;
    for (tags, names, datas) |tag, name, data| {
        switch (tag) {
            .file, .string, .comment => {},
            .call => {
                const leaf = universal.split_callee_parts(strings.get(name)).leaf;
                if (leaf.len > 0) try keys.append(scratch, binary_fuse.hash_key(leaf));
            },
            .import => {
                if (name != .empty) try keys.append(scratch, strings.hashes[@backingInt(name)]);
                if (data.a != 0) try keys.append(scratch, strings.hashes[data.a]);
            },
            .def, .ref, .binding, .typed => {
                if (name != .empty) try keys.append(scratch, strings.hashes[@backingInt(name)]);
            },
            .alias => {
                // A name query finds the alias by its own name and by its target.
                if (name != .empty) try keys.append(scratch, strings.hashes[@backingInt(name)]);
                if (data.b != 0) try keys.append(scratch, strings.hashes[data.b]);
            },
        }
    }
    try binary_fuse.build(scratch, keys.items, filter);
}

fn fill_zone(
    zone: *CodeIr.Zone,
    line_starts: []const u32,
    tags: []const Tag,
    subs: []const u8,
    starts: []const u32,
    has_tests: bool,
    patches: []const Patch,
) void {
    var min_line: u32 = std.math.maxInt(u32);
    var max_line: u32 = 0;
    var zone_has_tests = has_tests;
    for (tags, subs, starts) |tag, sub, start| {
        zone.counts[@backingInt(tag)] += 1;
        if (tag == .file) continue;
        const line = line_of(line_starts, start);
        min_line = @min(min_line, line);
        max_line = @max(max_line, line);
        switch (tag) {
            .def => if (sub < 64) {
                zone.def_kind_mask |= @as(u64, 1) << @intCast(sub);
            },
            .import => if (sub < 16) {
                zone.import_kind_mask |= @as(u16, 1) << @intCast(sub);
            },
            .ref => if (sub < 8) {
                zone.ref_kind_mask |= @as(u8, 1) << @intCast(sub);
            },
            .comment => if (sub < 8) {
                zone.comment_kind_mask |= @as(u8, 1) << @intCast(sub);
            },
            else => {},
        }
    }
    for (patches) |patch| {
        switch (patch.field) {
            .line => {
                min_line = @min(min_line, patch.a);
                max_line = @max(max_line, patch.a);
            },
            .test_block => if (patch.a == 1) {
                zone_has_tests = true;
            },
            else => {},
        }
    }
    zone.min_line = if (max_line == 0) 0 else min_line;
    zone.max_line = max_line;
    zone.zone_flags = if (zone_has_tests) 1 else 0;
}

fn item_hash_of(
    strings: Strings,
    tags: []const Tag,
    flags: []const CodeIr.Flags,
    subs: []const u8,
    names: []const StringId,
    parents: []const NodeIndex,
    datas: []const Data,
) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (tags, flags, subs, names, parents, datas) |tag, flag, sub, name, parent, data| {
        switch (tag) {
            .import => {
                hash_part(&hasher, strings.get(name));
                hash_part(&hasher, strings.get(@fromBackingInt(data.a)));
                // An exported import is a re-export edge: a toggle is an item change.
                hasher.update(&.{ 'i', sub, @intFromBool(flag.exported) });
            },
            .def => if (parent == .none) {
                hash_part(&hasher, strings.get(name));
                hasher.update(&.{ 'd', sub });
            },
            else => {},
        }
    }
    return hasher.final();
}

fn hash_part(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    const len: u32 = @intCast(bytes.len);
    hasher.update(std.mem.asBytes(&len));
    hasher.update(bytes);
}

const Parts = struct {
    tags: []const Tag,
    flags: []const Flags,
    subs: []const u8,
    names: []const StringId,
    starts: []const u32,
    parents: []const NodeIndex,
    subtree_ends: []const u32,
    datas: []const Data,
    extra: []const u32,
    strings: Strings,
    line_starts: []const u32,
    test_ranges: []const [2]u32,
    filter: []const u8,
    zone: CodeIr.Zone,
    item_hash: u64,
};

fn write_buffer(gpa: Allocator, meta: Meta, parts: Parts) Error![]align(8) u8 {
    const sources = [CodeIr.SECTION_COUNT][]const u8{
        std.mem.sliceAsBytes(parts.tags),
        std.mem.sliceAsBytes(parts.flags),
        parts.subs,
        std.mem.sliceAsBytes(parts.names),
        std.mem.sliceAsBytes(parts.starts),
        std.mem.sliceAsBytes(parts.parents),
        std.mem.sliceAsBytes(parts.subtree_ends),
        std.mem.sliceAsBytes(parts.datas),
        std.mem.sliceAsBytes(parts.extra),
        std.mem.sliceAsBytes(parts.strings.offsets),
        parts.strings.bytes,
        std.mem.sliceAsBytes(parts.strings.hashes),
        std.mem.sliceAsBytes(parts.line_starts),
        std.mem.sliceAsBytes(parts.test_ranges),
        parts.filter,
    };
    var header: CodeIr.Header = .{};
    var cursor: u64 = CodeIr.HEADER_BYTES;
    for (sources, 0..) |bytes, i| {
        cursor = std.mem.alignForward(u64, cursor, 8);
        if (cursor + bytes.len > CodeIr.BUFFER_BYTES_MAX) return error.TooLarge;
        header.sections[i] = .{ .offset = @intCast(cursor), .len = @intCast(bytes.len) };
        cursor += bytes.len;
    }
    const total_len: u32 = @intCast(std.mem.alignForward(u64, cursor, 8));
    const buffer = try gpa.alignedAlloc(u8, .@"8", total_len);
    errdefer comptime unreachable;
    @memset(buffer, 0);
    for (sources, 0..) |bytes, i| {
        @memcpy(buffer[header.sections[i].offset..][0..bytes.len], bytes);
    }
    header.frontend = @backingInt(meta.frontend);
    header.flags = @bitCast(meta.flags);
    header.schema_hash = meta.schema_hash;
    header.grammar_hash = meta.grammar_hash;
    header.content_hash = std.hash.Wyhash.hash(0, meta.content);
    header.item_hash = parts.item_hash;
    header.content_len = @intCast(meta.content.len);
    header.total_len = total_len;
    header.node_count = @intCast(parts.tags.len);
    header.string_count = @intCast(parts.strings.hashes.len);
    header.extra_len = @intCast(parts.extra.len);
    header.line_count = @intCast(parts.line_starts.len);
    header.test_range_count = @intCast(parts.test_ranges.len);
    header.filter_len = @intCast(parts.filter.len);
    header.zone = parts.zone;
    header.body_checksum = std.hash.Wyhash.hash(0, buffer[CodeIr.HEADER_BYTES..]);
    @memcpy(buffer[0..CodeIr.HEADER_BYTES], std.mem.asBytes(&header));
    return buffer;
}
