//! Admits a `CodeIr` buffer from outside (a disk cache, another process): every offset, index
//! and invariant that `View` and `materialize.zig` rely on is checked here, so a bad buffer is
//! an error, never an out-of-bounds read.
const std = @import("std");
const Allocator = std.mem.Allocator;
const CodeIr = @import("CodeIr.zig");
const binary_fuse = @import("binary_fuse.zig");
const universal = @import("../syntax/universal.zig");
const Finder = @import("../scout/finder.zig");

const Tag = CodeIr.Tag;
const NodeIndex = CodeIr.NodeIndex;

pub const Error = Allocator.Error || error{
    TooShort,
    Misaligned,
    BadMagic,
    BadVersion,
    BadEndian,
    BadFrontend,
    BadLength,
    BadSection,
    BadChecksum,
    BadStrings,
    BadLines,
    BadTestRanges,
    BadNode,
    BadTree,
    BadExtra,
    BadFilter,
    BadReserved,
};

pub fn validate(scratch: Allocator, bytes: []const u8) Error!void {
    if (bytes.len < CodeIr.HEADER_BYTES) return error.TooShort;
    if (@intFromPtr(bytes.ptr) % 8 != 0) return error.Misaligned;
    if (bytes.len > CodeIr.BUFFER_BYTES_MAX) return error.BadLength;
    var header: CodeIr.Header = undefined;
    @memcpy(std.mem.asBytes(&header), bytes[0..CodeIr.HEADER_BYTES]);
    if (!std.mem.eql(u8, &header.magic, &CodeIr.MAGIC)) return error.BadMagic;
    if (header.version != CodeIr.FORMAT_VERSION) return error.BadVersion;
    if (header.endian != CodeIr.ENDIAN_LITTLE) return error.BadEndian;
    // A reserved byte is zero in this version: a set byte is a newer writer or damage.
    if (!std.mem.allEqual(u8, &header._reserved, 0)) return error.BadReserved;
    _ = std.enums.fromInt(CodeIr.Frontend, header.frontend) orelse return error.BadFrontend;
    if (header.total_len != bytes.len) return error.BadLength;
    if (header.node_count == 0 or header.node_count > CodeIr.NODES_MAX) return error.BadLength;
    if (header.string_count == 0 or header.string_count > CodeIr.STRINGS_MAX) {
        return error.BadLength;
    }
    if (header.extra_len > CodeIr.EXTRA_MAX) return error.BadLength;
    try check_sections(&header);
    if (header.header_flags().padding != 0) return error.BadLength;
    const checksum = std.hash.Wyhash.hash(0, bytes[CodeIr.HEADER_BYTES..]);
    if (checksum != header.body_checksum) return error.BadChecksum;

    const view: CodeIr.View = .init(@alignCast(bytes));
    try check_strings(view);
    try check_lines(view);
    try check_test_ranges(view);
    binary_fuse.validate(view.filter) catch return error.BadFilter;
    try check_nodes(view);
    try check_tree(scratch, view);
    try check_file_record(scratch, view);
}

fn expected_count(header: *const CodeIr.Header, id: CodeIr.SectionId) u64 {
    return switch (id) {
        .tags, .flags, .subs, .names, .starts, .parents, .subtree_ends, .datas => header.node_count,
        .extra => header.extra_len,
        .string_offsets => @as(u64, header.string_count) + 1,
        .string_hashes => header.string_count,
        .string_bytes => std.math.maxInt(u64),
        .line_starts => header.line_count,
        .test_ranges => header.test_range_count,
        .filter => header.filter_len,
    };
}

fn check_sections(header: *const CodeIr.Header) Error!void {
    var previous_end: u64 = CodeIr.HEADER_BYTES;
    for (header.sections, 0..) |sec, i| {
        const id: CodeIr.SectionId = @fromBackingInt(@as(u8, @intCast(i)));
        if (sec.offset < CodeIr.HEADER_BYTES) return error.BadSection;
        if (sec.offset % 8 != 0) return error.BadSection;
        if (sec.offset < previous_end) return error.BadSection;
        const end = @as(u64, sec.offset) + sec.len;
        if (end > header.total_len) return error.BadSection;
        if (sec.len % id.element_bytes() != 0) return error.BadSection;
        const count = expected_count(header, id);
        if (count != std.math.maxInt(u64) and count * id.element_bytes() != sec.len) {
            return error.BadSection;
        }
        previous_end = end;
    }
}

fn check_strings(view: CodeIr.View) Error!void {
    const offsets = view.string_offsets;
    if (offsets.len < 2) return error.BadStrings;
    if (offsets[0] != 0 or offsets[1] != 0) return error.BadStrings;
    for (offsets[1..], offsets[0 .. offsets.len - 1]) |current, previous| {
        if (current < previous) return error.BadStrings;
    }
    if (offsets[offsets.len - 1] != view.string_bytes.len) return error.BadStrings;
    // The filter and the lookups trust these hashes: a stale hash would hide a name.
    if (view.string_hashes.len + 1 != offsets.len) return error.BadStrings;
    for (view.string_hashes, 0..) |hash, index| {
        const bytes = view.string_bytes[offsets[index]..offsets[index + 1]];
        if (binary_fuse.hash_key(bytes) != hash) return error.BadStrings;
    }
}

fn check_lines(view: CodeIr.View) Error!void {
    const starts = view.line_starts;
    if (starts.len == 0 or starts[0] != 0) return error.BadLines;
    for (starts[1..], starts[0 .. starts.len - 1]) |current, previous| {
        if (current <= previous) return error.BadLines;
        if (current > view.header.content_len) return error.BadLines;
    }
}

fn check_test_ranges(view: CodeIr.View) Error!void {
    var previous_last: u32 = 0;
    for (view.test_ranges, 0..) |range, i| {
        if (range[0] > range[1]) return error.BadTestRanges;
        if (i > 0 and range[0] <= previous_last) return error.BadTestRanges;
        previous_last = range[1];
    }
}

fn check_string(view: CodeIr.View, id: u32) Error!void {
    if (id >= view.header.string_count) return error.BadNode;
}

/// A call or binding names the import node it came from, or `.none`.
fn check_import_ref(view: CodeIr.View, value: u32) Error!void {
    if (value == @backingInt(NodeIndex.none)) return;
    if (value >= view.node_count()) return error.BadNode;
    if (view.tags[value] != .import) return error.BadNode;
}

fn check_extra(view: CodeIr.View, at: u32, words: u32) Error!void {
    if (@as(u64, at) + words > view.extra.len) return error.BadExtra;
}

fn sub_count(tag: Tag) u32 {
    return switch (tag) {
        .def => @typeInfo(Finder.DefKind).@"enum".field_names.len,
        .import => @typeInfo(universal.ImportKind).@"enum".field_names.len,
        .ref => @typeInfo(universal.RefKind).@"enum".field_names.len,
        .comment => @typeInfo(universal.CommentKind).@"enum".field_names.len,
        .file, .call, .string, .binding, .alias, .typed => 1,
    };
}

fn check_nodes(view: CodeIr.View) Error!void {
    // Read the tags as bytes first: an out-of-range enum value must not be loaded as `Tag`.
    const tag_bytes = view.bytes[view.header.section(.tags).offset..][0..view.node_count()];
    for (tag_bytes) |raw_tag| {
        if (raw_tag >= CodeIr.TAG_COUNT) return error.BadNode;
    }
    var counts: [CodeIr.TAG_COUNT]u32 = @splat(0);
    for (tag_bytes) |raw_tag| counts[raw_tag] += 1;
    if (!std.mem.eql(u32, &counts, &view.header.zone.counts)) return error.BadNode;
    for (0..view.node_count()) |i| {
        const tag = view.tags[i];
        if ((i == 0) != (tag == .file)) return error.BadNode;
        if (view.flags[i].padding != 0) return error.BadNode;
        if (view.subs[i] >= sub_count(tag)) return error.BadNode;
        try check_string(view, @backingInt(view.names[i]));
        if (view.starts[i] > view.header.content_len) return error.BadNode;
        const data = view.datas[i];
        switch (tag) {
            .file => try check_extra(view, data.a, CodeIr.FILE_RECORD_WORDS),
            .def => try check_extra(view, data.b, CodeIr.DEF_EXTRA_WORDS),
            .call => {
                try check_string(view, data.a);
                try check_import_ref(view, data.b);
            },
            .ref, .import => try check_string(view, data.a),
            .string => {
                try check_string(view, data.a);
                if (data.b < view.starts[i] or data.b > view.header.content_len) {
                    return error.BadNode;
                }
            },
            .comment => if (data.a < view.starts[i] or data.a > view.header.content_len) {
                return error.BadNode;
            },
            .binding => {
                try check_string(view, data.a);
                try check_import_ref(view, data.b);
            },
            .alias => {
                try check_string(view, data.a);
                try check_string(view, data.b);
            },
            .typed => {
                try check_string(view, data.a);
                try check_extra(view, data.b, CodeIr.TYPED_EXTRA_WORDS);
            },
        }
        switch (tag) {
            .def => try check_def_extra(view, data.b, view.starts[i]),
            .typed => {
                const record = view.extra[data.b..][0..CodeIr.TYPED_EXTRA_WORDS];
                try check_string(view, record[0]);
                try check_string(view, record[1]);
            },
            else => {},
        }
    }
}

fn check_def_extra(view: CodeIr.View, at: u32, start_byte: u32) Error!void {
    const record = view.extra[at..][0..CodeIr.DEF_EXTRA_WORDS];
    // record[0] is the end byte of the def.
    if (record[0] < start_byte or record[0] > view.header.content_len) return error.BadExtra;
    if (record[1] == CodeIr.SIGNATURE_IN_STRING) return check_string(view, record[3]);
    if (@as(u64, record[1]) + record[2] > view.header.content_len) return error.BadExtra;
}

/// Pre-order: each subtree ends inside its container's, and a parent is an earlier def that
/// holds the node in its subtree.
fn check_tree(scratch: Allocator, view: CodeIr.View) Error!void {
    const total = view.node_count();
    if (view.subtree_ends[0] != total) return error.BadTree;
    if (view.parents[0] != .none) return error.BadTree;
    const stack = try scratch.alloc(u32, total);
    defer scratch.free(stack);
    var depth: u32 = 1;
    stack[0] = 0;
    var i: u32 = 1;
    while (i < total) : (i += 1) {
        const end = view.subtree_ends[i];
        if (end <= i or end > total) return error.BadTree;
        while (view.subtree_ends[stack[depth - 1]] <= i) depth -= 1;
        if (end > view.subtree_ends[stack[depth - 1]]) return error.BadTree;
        if (view.starts[i] < view.starts[i - 1]) return error.BadTree;
        stack[depth] = i;
        depth += 1;
        if (view.parents[i].unwrap()) |parent| {
            if (parent >= i) return error.BadTree;
            if (view.tags[parent] != .def) return error.BadTree;
            if (view.subtree_ends[parent] <= i) return error.BadTree;
        }
    }
}

fn check_file_record(scratch: Allocator, view: CodeIr.View) Error!void {
    const record = view.extra[view.datas[0].a..][0..CodeIr.FILE_RECORD_WORDS];
    const patch_words = @as(u64, record[1]) * CodeIr.PATCH_WORDS;
    if (record[0] + patch_words > view.extra.len) return error.BadExtra;
    const patches = view.extra[record[0]..][0..@intCast(patch_words)];
    var index: usize = 0;
    var previous_node: u32 = 0;
    while (index < patches.len) : (index += CodeIr.PATCH_WORDS) {
        const node = patches[index];
        if (node >= view.node_count() or node < previous_node) return error.BadExtra;
        previous_node = node;
        const field_raw: u8 = @truncate(patches[index + 1]);
        const value_raw: u8 = @truncate(patches[index + 1] >> 8);
        if (patches[index + 1] >> 16 != 0) return error.BadExtra;
        const field = std.enums.fromInt(CodeIr.PatchField, field_raw) orelse
            return error.BadExtra;
        const value = std.enums.fromInt(CodeIr.PatchValue, value_raw) orelse
            return error.BadExtra;
        // A line or test_block patch is a number; a text patch is a string or a source range.
        switch (field) {
            .line => if (value != .number) return error.BadExtra,
            .test_block => {
                if (value != .number) return error.BadExtra;
                if (patches[index + 2] > 2) return error.BadExtra;
            },
            .enclosing, .enclosing_type, .text, .resolved_path, .callee => {
                if (value == .number) return error.BadExtra;
            },
        }
        switch (value) {
            .string => try check_string(view, patches[index + 2]),
            .range => {
                const end = @as(u64, patches[index + 2]) + patches[index + 3];
                if (end > view.header.content_len) return error.BadExtra;
            },
            .number => {},
        }
    }
    // A node has one tag, so one table finds a node listed twice in any order.
    const listed = try scratch.alloc(bool, view.node_count());
    defer scratch.free(listed);
    @memset(listed, false);
    for (0..CodeIr.TAG_COUNT) |tag_index| {
        const at = record[2 + 2 * tag_index];
        const len = record[3 + 2 * tag_index];
        if (@as(u64, at) + len > view.extra.len) return error.BadExtra;
        // Materialization sizes its rows by the zone count: an order lists each node once.
        if (len != 0 and len != view.header.zone.counts[tag_index]) return error.BadExtra;
        for (view.extra[at..][0..len]) |node| {
            if (node >= view.node_count()) return error.BadExtra;
            if (@backingInt(view.tags[node]) != tag_index) return error.BadExtra;
            if (listed[node]) return error.BadExtra;
            listed[node] = true;
        }
    }
}
