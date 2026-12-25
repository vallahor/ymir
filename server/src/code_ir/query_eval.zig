//! Predicates on a CodeIr `View` before any row is made (design §7). A string predicate runs
//! once per distinct string of the buffer (dictionary level) into a bitset; a kind predicate
//! once per sub value; the line, end_line and test_block checks read the columns and make no
//! text. `select` gives the nodes whose rows pass, in row order; `materialize.rows_at` then
//! makes only those rows (late materialization). Each result equals the check on the row.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const materialize = @import("materialize.zig");
const binary_fuse = @import("binary_fuse.zig");
const regex = @import("../regex/regex.zig");
const universal = @import("../syntax/universal.zig");

const View = CodeIr.View;
const Tag = CodeIr.Tag;
const StringId = CodeIr.StringId;

/// The checks of a predicate: the same set and meaning as the repo query `where` clauses.
pub const Op = enum(u8) {
    eq_str,
    ne_str,
    eq_bool,
    ne_bool,
    eq_int,
    ne_int,
    gt_int,
    lt_int,
    ge_int,
    le_int,
    prefix,
    not_prefix,
    suffix,
    not_suffix,
    contains,
    not_contains,
    icontains,
    not_icontains,
    is_null,
    not_null,
    in_str_set,
    not_in_str_set,
    match_re,
    not_match_re,
};

/// A column that a predicate reads from the view; each is the row field of the same meaning.
pub const Column = enum {
    /// `names[node]`: a def or ref name, an import target.
    name,
    /// A call callee: `names[node]`, or its `.callee` patch.
    callee,
    /// `datas[node].a` as a string; the callee when that string is empty.
    resolved_callee,
    /// `datas[node].a` as a string: an import alias.
    alias,
    /// The tag name of `subs[node]`: a def kind or a ref kind.
    kind,
    line,
    /// `datas[node].a` of a def.
    end_line,
    test_block,
};

const ColumnClass = enum { string, int, boolean };

fn column_class(column: Column) ColumnClass {
    return switch (column) {
        .name, .callee, .resolved_callee, .alias, .kind => .string,
        .line, .end_line => .int,
        .test_block => .boolean,
    };
}

pub const Predicate = struct {
    column: Column,
    op: Op,
    str: []const u8 = "",
    int: i64 = 0,
    boolean: bool = false,
    str_set: ?*const std.hash_map.String(void) = null,
    matcher: ?*regex.Matcher = null,
};

pub const PREDICATES_MAX: u32 = 8;
/// The strings whose predicate bits stay on the stack; a larger table takes `scratch`.
pub const DICT_STACK_STRINGS_MAX: u32 = 4096;
const DICT_STACK_WORDS: u32 = DICT_STACK_STRINGS_MAX / 64;
/// The needles that `fuse_excludes` probes at most; more are not probed.
pub const FUSE_PROBES_MAX: u32 = 256;

comptime {
    assert(DICT_STACK_STRINGS_MAX % 64 == 0);
}

pub const Stats = struct {
    /// String predicate runs on the dictionary: one per distinct string and predicate.
    dict_evals: u32 = 0,
    /// String predicate runs on a patched value: one per patched node and predicate.
    patch_evals: u32 = 0,
};

pub const Error = Allocator.Error || error{ SourceMismatch, TooManyPredicates, Unsupported };

/// True when `select` can check `predicate` on the nodes of `tag` with the row meaning.
pub fn supports(tag: Tag, predicate: Predicate) bool {
    const column_ok = switch (predicate.column) {
        .name => tag == .def or tag == .ref or tag == .import,
        .callee, .resolved_callee => tag == .call,
        .alias => tag == .import,
        .kind => tag == .def or tag == .ref,
        .line => tag != .file and tag != .binding and tag != .alias and tag != .typed,
        .end_line => tag == .def,
        .test_block => tag == .def or tag == .call or tag == .ref or tag == .import,
    };
    if (!column_ok) return false;
    const op = predicate.op;
    return switch (column_class(predicate.column)) {
        .string => switch (op) {
            .eq_str, .ne_str, .prefix, .not_prefix, .suffix, .not_suffix => true,
            .contains, .not_contains, .icontains, .not_icontains => true,
            .is_null, .not_null => true,
            .in_str_set, .not_in_str_set => predicate.str_set != null,
            .match_re, .not_match_re => predicate.matcher != null,
            .eq_bool, .ne_bool, .eq_int, .ne_int, .gt_int, .lt_int, .ge_int, .le_int => false,
        },
        .int => switch (op) {
            .eq_int, .ne_int, .gt_int, .lt_int, .ge_int, .le_int => true,
            else => false,
        },
        .boolean => switch (op) {
            .eq_bool, .ne_bool, .is_null, .not_null => true,
            else => false,
        },
    };
}

/// The check of a string predicate on one value, as the `where` clause on a string cell.
pub fn string_passes(predicate: Predicate, value: []const u8) bool {
    const needle = predicate.str;
    return switch (predicate.op) {
        .eq_str => std.mem.eql(u8, value, needle),
        .ne_str => !std.mem.eql(u8, value, needle),
        .prefix => std.mem.startsWith(u8, value, needle),
        .not_prefix => !std.mem.startsWith(u8, value, needle),
        .suffix => std.mem.endsWith(u8, value, needle),
        .not_suffix => !std.mem.endsWith(u8, value, needle),
        .contains => std.mem.find(u8, value, needle) != null,
        .not_contains => std.mem.find(u8, value, needle) == null,
        .icontains => contains_ascii_ci(value, needle),
        .not_icontains => !contains_ascii_ci(value, needle),
        .is_null => value.len == 0,
        .not_null => value.len > 0,
        .in_str_set => predicate.str_set.?.contains(value),
        .not_in_str_set => !predicate.str_set.?.contains(value),
        .match_re => predicate.matcher.?.is_match(value) catch false,
        .not_match_re => !(predicate.matcher.?.is_match(value) catch false),
        .eq_bool, .ne_bool, .eq_int, .ne_int, .gt_int, .lt_int, .ge_int, .le_int => unreachable,
    };
}

fn int_passes(op: Op, value: i64, wanted: i64) bool {
    return switch (op) {
        .eq_int => value == wanted,
        .ne_int => value != wanted,
        .gt_int => value > wanted,
        .lt_int => value < wanted,
        .ge_int => value >= wanted,
        .le_int => value <= wanted,
        else => unreachable,
    };
}

fn test_block_passes(op: Op, value: ?bool, wanted: bool) bool {
    return switch (op) {
        .eq_bool => value != null and value.? == wanted,
        .ne_bool => value == null or value.? != wanted,
        .is_null => value == null,
        .not_null => value != null,
        else => unreachable,
    };
}

fn contains_ascii_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

/// The count of the string table, the empty string 0 included.
pub fn string_count(view: View) u32 {
    assert(view.string_offsets.len > 0);
    return @intCast(view.string_offsets.len - 1);
}

/// True when a patch of the buffer sets `field` on some node.
pub fn has_patch(view: View, field: CodeIr.PatchField) bool {
    const patches = view.patches();
    var at: usize = 0;
    while (at < patches.len) : (at += CodeIr.PATCH_WORDS) {
        if (@as(u8, @truncate(patches[at + 1])) == @backingInt(field)) return true;
    }
    return false;
}

/// True when the name filter of the buffer proves that no def, ref or import (target or
/// alias) name and no call leaf is one of `needles`; false: maybe.
pub fn fuse_excludes(view: View, needles: []const []const u8) bool {
    if (view.filter.len == 0) return false;
    if (needles.len == 0 or needles.len > FUSE_PROBES_MAX) return false;
    for (needles) |needle| {
        if (needle.len == 0) return false;
        if (binary_fuse.maybe_contains(view.filter, binary_fuse.hash_key(needle))) return false;
    }
    return true;
}

/// The bytes `[lo, hi)` whose line is in a line range; `negate` keeps the bytes out of it.
const LineBytes = struct {
    lo: u64,
    hi: u64,
    negate: bool,

    fn passes(range: LineBytes, byte: u32) bool {
        const inside = range.lo <= byte and byte < range.hi;
        return inside != range.negate;
    }
};

/// The first byte of `line` (from 1): 0 before line 2, the maximum past the last line.
fn line_start_byte(view: View, line: i64) u64 {
    if (line <= 1) return 0;
    const index = line - 1;
    if (index >= view.line_starts.len) return std.math.maxInt(u64);
    return view.line_starts[@intCast(index)];
}

/// `view.line_of(byte)` is in `[first, last]` iff `start(first) <= byte < start(last + 1)`.
fn line_bytes(view: View, op: Op, wanted: i64) LineBytes {
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    const first: i64, const last: i64, const negate = switch (op) {
        .eq_int => .{ wanted, wanted, false },
        .ne_int => .{ wanted, wanted, true },
        .gt_int => .{ wanted +| 1, max, false },
        .ge_int => .{ wanted, max, false },
        .lt_int => .{ min, wanted -| 1, false },
        .le_int => .{ min, wanted, false },
        else => unreachable,
    };
    return .{
        .lo = line_start_byte(view, first),
        .hi = line_start_byte(view, last +| 1),
        .negate = negate,
    };
}

const KIND_UNKNOWN: u8 = 0;
const KIND_FAIL: u8 = 1;
const KIND_PASS: u8 = 2;

/// The per-file state of one predicate.
const Kernel = struct {
    predicate: Predicate,
    /// String columns: bit `id` is the predicate on string `id`.
    bits: []const u64 = &.{},
    /// `.line`: the byte range of the lines that pass.
    range: LineBytes = .{ .lo = 0, .hi = 0, .negate = false },
    /// `.kind`: `KIND_*` for each sub value, filled at first use.
    kind_states: [256]u8 = @splat(KIND_UNKNOWN),
};

/// The fields that patches of the buffer set, one bit per `PatchField`.
const PatchedFields = struct {
    line: bool,
    test_block: bool,
    callee: bool,
};

fn dict_bit(bits: []const u64, id: StringId) bool {
    const index = @backingInt(id);
    return (bits[index >> 6] >> @intCast(index & 63)) & 1 != 0;
}

fn fill_dict(view: View, predicate: Predicate, bits: []u64, stats: ?*Stats) void {
    @memset(bits, 0);
    const count = string_count(view);
    for (0..count) |index| {
        if (!string_passes(predicate, view.string(.of(@intCast(index))))) continue;
        bits[index >> 6] |= @as(u64, 1) << @intCast(index & 63);
    }
    if (stats) |counters| counters.dict_evals += count;
}

fn fill_name_filter_dict(
    view: View,
    filter: universal.NameFilter,
    bits: []u64,
    stats: ?*Stats,
) void {
    @memset(bits, 0);
    const count = string_count(view);
    for (0..count) |index| {
        if (!filter.matches(view.string(.of(@intCast(index))))) continue;
        bits[index >> 6] |= @as(u64, 1) << @intCast(index & 63);
    }
    if (stats) |counters| counters.dict_evals += count;
}

fn name_filter_passes(
    context: *const materialize.Context,
    tag: Tag,
    filter: universal.NameFilter,
    bits: []const u64,
    patched: PatchedFields,
    node: u32,
    stats: ?*Stats,
) bool {
    if (tag == .call and patched.callee and context.patch(node, .callee) != null) {
        if (stats) |counters| counters.patch_evals += 1;
        return filter.matches(context.callee(node));
    }
    return dict_bit(bits, context.view.names[node]);
}

/// The check of one predicate on one node, from the columns and the per-file state.
fn node_passes(
    context: *const materialize.Context,
    kernel: *Kernel,
    patched: PatchedFields,
    node: u32,
    stats: ?*Stats,
) bool {
    const view = context.view;
    const predicate = kernel.predicate;
    switch (predicate.column) {
        .name => return dict_bit(kernel.bits, view.names[node]),
        .alias => return dict_bit(kernel.bits, .of(view.datas[node].a)),
        .callee, .resolved_callee => {
            if (predicate.column == .resolved_callee) {
                const resolved: StringId = .of(view.datas[node].a);
                if (view.string(resolved).len > 0) return dict_bit(kernel.bits, resolved);
            }
            if (patched.callee and context.patch(node, .callee) != null) {
                if (stats) |counters| counters.patch_evals += 1;
                return string_passes(predicate, context.callee(node));
            }
            return dict_bit(kernel.bits, view.names[node]);
        },
        .kind => {
            const sub = view.subs[node];
            if (kernel.kind_states[sub] == KIND_UNKNOWN) {
                const name = materialize.kind_name(view.tags[node], sub);
                const passes = string_passes(predicate, name);
                kernel.kind_states[sub] = if (passes) KIND_PASS else KIND_FAIL;
            }
            return kernel.kind_states[sub] == KIND_PASS;
        },
        .line => {
            if (patched.line) {
                if (context.patch(node, .line)) |hit| {
                    return int_passes(predicate.op, hit.a, predicate.int);
                }
            }
            return kernel.range.passes(view.starts[node]);
        },
        .end_line => return int_passes(predicate.op, view.datas[node].a, predicate.int),
        .test_block => {
            const value: ?bool = if (patched.test_block)
                context.test_block(node)
            else if (context.test_known)
                view.flags[node].in_test
            else
                null;
            return test_block_passes(predicate.op, value, predicate.boolean);
        },
    }
}

/// Result of `select_filtered`: surviving nodes and how many passed the name filter first.
pub const Selection = struct {
    nodes: []u32,
    pre_count: u32,
};

/// The nodes of `tag` whose rows pass every predicate, in the order `materialize` makes the
/// rows. `scratch` holds the result and the dictionary bits of a large string table.
pub fn select(
    scratch: Allocator,
    view: View,
    source: materialize.SourceView,
    tag: Tag,
    predicates: []const Predicate,
    stats: ?*Stats,
) Error![]u32 {
    return (try select_filtered(scratch, view, source, tag, .{}, predicates, stats)).nodes;
}

/// As `select`, evaluating an optional call/ref `name_filter` on the string dictionary before
/// `predicates`. `pre_count` counts nodes passing `name_filter`, matching `filter_cached_scan`.
pub fn select_filtered(
    scratch: Allocator,
    view: View,
    source: materialize.SourceView,
    tag: Tag,
    name_filter: universal.NameFilter,
    predicates: []const Predicate,
    stats: ?*Stats,
) Error!Selection {
    if (predicates.len > PREDICATES_MAX) return error.TooManyPredicates;
    for (predicates) |predicate| {
        if (!supports(tag, predicate)) return error.Unsupported;
    }
    const use_nf = (tag == .call or tag == .ref) and name_filter.active();
    const context: materialize.Context = try .init(view, source);
    const patched: PatchedFields = .{
        .line = has_patch(view, .line),
        .test_block = has_patch(view, .test_block),
        .callee = has_patch(view, .callee),
    };
    const total = materialize.count_of(view, tag);
    // With no test info and no patch, test_block is null on every node: one check per file.
    if (!use_nf and !patched.test_block and !context.test_known) {
        for (predicates) |predicate| {
            if (predicate.column != .test_block) continue;
            if (!test_block_passes(predicate.op, null, predicate.boolean)) {
                return .{ .nodes = &.{}, .pre_count = total };
            }
        }
    }
    const strings = string_count(view);
    const words: u32 = (strings + 63) / 64;
    var string_predicates: u32 = if (use_nf) 1 else 0;
    for (predicates) |predicate| {
        if (column_class(predicate.column) == .string and predicate.column != .kind) {
            string_predicates += 1;
        }
    }
    var stack_words: [(PREDICATES_MAX + 1) * DICT_STACK_WORDS]u64 = undefined;
    const all_bits: []u64 = if (strings <= DICT_STACK_STRINGS_MAX)
        stack_words[0 .. words * string_predicates]
    else
        try scratch.alloc(u64, words * string_predicates);
    var used_words: u32 = 0;
    var nf_bits: []const u64 = &.{};
    if (use_nf) {
        const bits = all_bits[used_words..][0..words];
        used_words += words;
        fill_name_filter_dict(view, name_filter, bits, stats);
        nf_bits = bits;
    }
    var kernels: [PREDICATES_MAX]Kernel = undefined;
    for (predicates, kernels[0..predicates.len]) |predicate, *kernel| {
        kernel.* = .{ .predicate = predicate };
        switch (predicate.column) {
            .name, .callee, .resolved_callee, .alias => {
                const bits = all_bits[used_words..][0..words];
                used_words += words;
                fill_dict(view, predicate, bits, stats);
                kernel.bits = bits;
            },
            .line => kernel.range = line_bytes(view, predicate.op, predicate.int),
            .kind, .end_line, .test_block => {},
        }
    }
    assert(used_words == all_bits.len);
    const out = try scratch.alloc(u32, total);
    var count: u32 = 0;
    var pre_count: u32 = 0;
    var it: materialize.NodeIterator = .init(view, tag);
    nodes: while (it.next()) |node| {
        if (use_nf and !name_filter_passes(&context, tag, name_filter, nf_bits, patched, node, stats)) {
            continue :nodes;
        }
        pre_count += 1;
        for (kernels[0..predicates.len]) |*kernel| {
            if (!node_passes(&context, kernel, patched, node, stats)) continue :nodes;
        }
        out[count] = node;
        count += 1;
    }
    return .{ .nodes = out[0..count], .pre_count = pre_count };
}
