//! The lowered syntax facts of one file: one relocatable, little-endian buffer that a query reads
//! with no parse and no pointer fix-up. `builder.zig` writes it, `validate.zig` admits a buffer
//! from outside, and `materialize.zig` gives the legacy rows back from a `View` and the source.
//! The layout holds no per-language field: every language, built in or installed at run time,
//! lowers to the same tags; `Header.grammar_hash` and `Header.schema_hash` tell what made it.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const MAGIC: [8]u8 = "YMIRCIR\x01".*;
pub const FORMAT_VERSION: u16 = 1;
pub const ENDIAN_LITTLE: u8 = 1;
pub const HEADER_BYTES: u32 = 288;
/// Parent walks (`enclosing`, `enclosing_type`) stop at this depth.
pub const DEPTH_MAX: u32 = 64;
/// Nodes, strings and extra words of one buffer; a bigger file is not lowered.
pub const NODES_MAX: u32 = 1 << 24;
pub const STRINGS_MAX: u32 = 1 << 24;
pub const EXTRA_MAX: u32 = 1 << 26;
pub const BUFFER_BYTES_MAX: u32 = 1 << 30;
pub const SECTION_COUNT: u32 = 15;

comptime {
    // The buffer is written in host order; every supported target is little endian.
    assert(builtin.cpu.arch.endian() == .little);
}

pub const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn of(index: u32) NodeIndex {
        assert(index != std.math.maxInt(u32));
        return @fromBackingInt(index);
    }

    pub fn unwrap(node: NodeIndex) ?u32 {
        return if (node == .none) null else @backingInt(node);
    }
};

/// Index into the string table; 0 is always the empty string.
pub const StringId = enum(u32) {
    empty = 0,
    _,

    pub fn of(index: u32) StringId {
        return @fromBackingInt(index);
    }
};

pub const ExtraIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn of(index: u32) ExtraIndex {
        assert(index != std.math.maxInt(u32));
        return @fromBackingInt(index);
    }

    pub fn unwrap(extra: ExtraIndex) ?u32 {
        return if (extra == .none) null else @backingInt(extra);
    }
};

pub const FileId = enum(u32) { none = std.math.maxInt(u32), _ };

/// A half-open range `[start, end)` of indices.
pub const SubRange = extern struct { start: u32, end: u32 };

/// The kind of a node. Every frontend maps its syntax to these tags; none is per language.
pub const Tag = enum(u8) {
    file,
    def,
    import,
    binding,
    alias,
    typed,
    call,
    ref,
    string,
    comment,
};
pub const TAG_COUNT: u32 = @typeInfo(Tag).@"enum".field_names.len;

pub const Flags = bitpack struct(u8) {
    in_test: bool = false,
    is_member: bool = false,
    is_module: bool = false,
    exported: bool = false,
    has_extra: bool = false,
    padding: u3 = 0,
};

/// Two words whose meaning the tag gives (see `builder.zig` for each tag).
pub const Data = extern struct { a: u32 = 0, b: u32 = 0 };

/// One node; `std.MultiArrayList(IrNode)` keeps each field in its own section.
pub const IrNode = struct {
    tag: Tag,
    flags: Flags,
    sub: u8,
    name: StringId,
    start_byte: u32,
    parent: NodeIndex,
    subtree_end: u32,
    data: Data,
};

/// Where a section lies in the buffer, in bytes from the buffer start.
pub const Section = extern struct { offset: u32 = 0, len: u32 = 0 };

pub const SectionId = enum(u8) {
    tags,
    flags,
    subs,
    names,
    starts,
    parents,
    subtree_ends,
    datas,
    extra,
    string_offsets,
    string_bytes,
    string_hashes,
    line_starts,
    test_ranges,
    filter,

    /// The size of one element of the section, in bytes.
    pub fn element_bytes(id: SectionId) u32 {
        return switch (id) {
            .tags, .flags, .subs, .string_bytes, .filter => 1,
            .names, .starts, .parents, .subtree_ends, .extra => 4,
            .string_offsets, .line_starts => 4,
            .datas, .test_ranges, .string_hashes => 8,
        };
    }
};

comptime {
    assert(@typeInfo(SectionId).@"enum".field_names.len == SECTION_COUNT);
}

/// What wrote the nodes.
pub const Frontend = enum(u8) {
    /// The existing extractors, run once; their rows are encoded as they are.
    lower_v0 = 0,
    /// A direct walk of the syntax tree.
    tree_sitter = 1,
    /// No grammar: rows found by text, not proved.
    approximate = 2,
};

pub const HeaderFlags = bitpack struct(u32) {
    /// A syntax tree gave the nodes.
    proved: bool = false,
    /// The test ranges are known; false: `test_block` is null.
    test_known: bool = false,
    /// The binding, alias and typed nodes are present.
    into_known: bool = false,
    calls_truncated: bool = false,
    refs_truncated: bool = false,
    padding: u27 = 0,
};

/// Summary statistics of the buffer, for pruning without a read of the nodes.
pub const Zone = extern struct {
    min_line: u32 = 0,
    max_line: u32 = 0,
    /// Bit `k`: a def of `DefKind` `k`.
    def_kind_mask: u64 = 0,
    import_kind_mask: u16 = 0,
    ref_kind_mask: u8 = 0,
    comment_kind_mask: u8 = 0,
    zone_flags: u32 = 0,
    /// Nodes of each tag.
    counts: [TAG_COUNT]u32 = @splat(0),
};

pub const Header = extern struct {
    magic: [8]u8 = MAGIC,
    version: u16 = FORMAT_VERSION,
    endian: u8 = ENDIAN_LITTLE,
    frontend: u8 = 0,
    flags: u32 = 0,
    /// The merged lowering config and the active outline query.
    schema_hash: u64 = 0,
    /// The identity and ABI of the grammar (built in or installed).
    grammar_hash: u64 = 0,
    content_hash: u64 = 0,
    /// Imports and top-level defs: a change means dependents need a new resolution.
    item_hash: u64 = 0,
    content_len: u32 = 0,
    total_len: u32 = 0,
    node_count: u32 = 0,
    string_count: u32 = 0,
    extra_len: u32 = 0,
    line_count: u32 = 0,
    test_range_count: u32 = 0,
    filter_len: u32 = 0,
    sections: [SECTION_COUNT]Section = @splat(.{}),
    zone: Zone = .{},
    /// Wyhash of the bytes after the header.
    body_checksum: u64 = 0,
    _reserved: [16]u8 = @splat(0),

    pub fn header_flags(header: *const Header) HeaderFlags {
        return @bitCast(header.flags);
    }

    pub fn section(header: *const Header, id: SectionId) Section {
        return header.sections[@backingInt(id)];
    }
};

comptime {
    assert(@sizeOf(Zone) == 64);
    assert(@sizeOf(Header) == HEADER_BYTES);
    assert(@alignOf(Header) == 8);
    assert(@offsetOf(Header, "zone") % 8 == 0);
}

/// What a patch sets, in place of the derived value.
pub const PatchField = enum(u8) {
    line,
    enclosing,
    enclosing_type,
    text,
    test_block,
    resolved_path,
    /// A callee that does not start at the first byte of its call (`a().b()`, `new C()`,
    /// `try f()`): its range in the source, or a string when the source does not hold it.
    callee,
};
pub const PATCH_FIELD_COUNT: u32 = @typeInfo(PatchField).@"enum".field_names.len;

/// How the words `a` and `b` of a patch hold the value.
pub const PatchValue = enum(u8) {
    /// `a`: a `StringId`.
    string,
    /// `a`: the first byte in the source, `b`: the length.
    range,
    /// `a`: a number (a line, or 0 false, 1 true, 2 null).
    number,
};

pub const PATCH_WORDS: u32 = 4;
/// The record of node 0: the patch list, then the emission order of each tag.
pub const FILE_RECORD_WORDS: u32 = 2 + 2 * TAG_COUNT;
/// The record of a def: end byte, signature start, signature length, signature string.
pub const DEF_EXTRA_WORDS: u32 = 4;
/// The record of a typed name: resolved type, resolved path, scope end line, scope end byte.
pub const TYPED_EXTRA_WORDS: u32 = 4;
/// `sig_start` value for a signature held as a string, not as a source range.
pub const SIGNATURE_IN_STRING: u32 = std.math.maxInt(u32);

/// A read-only view of a valid buffer. `init` is O(1): it only slices sections.
pub const View = struct {
    bytes: []align(8) const u8,
    header: *const Header,
    tags: []const Tag,
    flags: []const Flags,
    subs: []const u8,
    names: []const StringId,
    starts: []const u32,
    parents: []const NodeIndex,
    subtree_ends: []const u32,
    datas: []const Data,
    extra: []const u32,
    string_offsets: []const u32,
    string_bytes: []const u8,
    string_hashes: []const u64,
    line_starts: []const u32,
    test_ranges: []const [2]u32,
    filter: []const u8,

    /// `bytes` must have passed `validate.validate` (or come from `Builder.finish`).
    pub fn init(bytes: []align(8) const u8) View {
        assert(bytes.len >= HEADER_BYTES);
        const header: *const Header = @ptrCast(bytes.ptr);
        assert(header.total_len == bytes.len);
        return .{
            .bytes = bytes,
            .header = header,
            .tags = slice_of(Tag, bytes, header.section(.tags)),
            .flags = slice_of(Flags, bytes, header.section(.flags)),
            .subs = slice_of(u8, bytes, header.section(.subs)),
            .names = slice_of(StringId, bytes, header.section(.names)),
            .starts = slice_of(u32, bytes, header.section(.starts)),
            .parents = slice_of(NodeIndex, bytes, header.section(.parents)),
            .subtree_ends = slice_of(u32, bytes, header.section(.subtree_ends)),
            .datas = slice_of(Data, bytes, header.section(.datas)),
            .extra = slice_of(u32, bytes, header.section(.extra)),
            .string_offsets = slice_of(u32, bytes, header.section(.string_offsets)),
            .string_bytes = slice_of(u8, bytes, header.section(.string_bytes)),
            .string_hashes = slice_of(u64, bytes, header.section(.string_hashes)),
            .line_starts = slice_of(u32, bytes, header.section(.line_starts)),
            .test_ranges = slice_of([2]u32, bytes, header.section(.test_ranges)),
            .filter = slice_of(u8, bytes, header.section(.filter)),
        };
    }

    fn slice_of(comptime T: type, bytes: []align(8) const u8, sec: Section) []const T {
        assert(sec.offset % @alignOf(T) == 0);
        assert(sec.len % @sizeOf(T) == 0);
        const raw = bytes[sec.offset..][0..sec.len];
        const ptr: [*]const T = @ptrCast(@alignCast(raw.ptr));
        return ptr[0..@divExact(sec.len, @sizeOf(T))];
    }

    pub fn node_count(view: View) u32 {
        return view.header.node_count;
    }

    pub fn header_flags(view: View) HeaderFlags {
        return view.header.header_flags();
    }

    pub fn string(view: View, id: StringId) []const u8 {
        const index: u32 = @backingInt(id);
        assert(index + 1 < view.string_offsets.len);
        const start = view.string_offsets[index];
        const end = view.string_offsets[index + 1];
        return view.string_bytes[start..end];
    }

    /// The line (from 1) of a byte of the source.
    pub fn line_of(view: View, byte: u32) u32 {
        assert(view.line_starts.len > 0);
        var low: usize = 0;
        var high: usize = view.line_starts.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (view.line_starts[middle] <= byte) low = middle else high = middle;
        }
        return @intCast(low + 1);
    }

    /// Whether `inner` is in the subtree of `outer` (pre-order ranges, O(1)).
    pub fn inside(view: View, outer: u32, inner: u32) bool {
        assert(outer < view.node_count());
        assert(inner < view.node_count());
        return outer <= inner and inner < view.subtree_ends[outer];
    }

    /// The extra words `[index, index + len)`.
    pub fn extra_words(view: View, index: ExtraIndex, len: u32) []const u32 {
        const start = index.unwrap().?;
        return view.extra[start..][0..len];
    }

    pub fn file_record(view: View) []const u32 {
        assert(view.tags[0] == .file);
        return view.extra_words(@fromBackingInt(view.datas[0].a), FILE_RECORD_WORDS);
    }

    /// The patch words of node 0's record: `PATCH_WORDS` per patch, sorted by node.
    pub fn patches(view: View) []const u32 {
        const record = view.file_record();
        return view.extra[record[0]..][0 .. record[1] * PATCH_WORDS];
    }

    /// The emission order of `tag` (node indices); empty: pre-order is the emission order.
    pub fn order(view: View, tag: Tag) []const u32 {
        const record = view.file_record();
        const at = 2 + 2 * @as(u32, @backingInt(tag));
        return view.extra[record[at]..][0..record[at + 1]];
    }
};
