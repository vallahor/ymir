//! The tree-sitter C API that the syntax finder uses, bound by hand (no header, no translate-c).
//! Each declaration has the exact C signature of `include/tree_sitter/api.h` of the runtime that
//! build.zig compiles (0.27.1).

pub const Language = opaque {};
pub const Parser = opaque {};
pub const Tree = opaque {};
pub const Query = opaque {};
pub const QueryCursor = opaque {};

/// The grammar ABI range this runtime loads (TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION to
/// TREE_SITTER_LANGUAGE_VERSION).
pub const LANGUAGE_VERSION_MIN: u32 = 13;
pub const LANGUAGE_VERSION_MAX: u32 = 15;

pub const Point = extern struct {
    row: u32,
    column: u32,
};

pub const Node = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const Tree,
};

pub const TreeCursor = extern struct {
    tree: ?*const anyopaque,
    id: ?*const anyopaque,
    context: [3]u32,
};

pub const QueryCapture = extern struct {
    node: Node,
    index: u32,
};

pub const QueryMatch = extern struct {
    id: u32,
    pattern_index: u16,
    capture_count: u16,
    captures: [*]const QueryCapture,
};

pub const PredicateStepType = enum(c_int) { done = 0, capture = 1, string = 2 };

pub const PredicateStep = extern struct {
    type: PredicateStepType,
    value_id: u32,
};

pub const QueryError =
    enum(c_int) { none = 0, syntax, node_type, field, capture, structure, language, _ };

pub const InputEncoding = enum(c_int) { utf8 = 0, utf16le, utf16be, custom };

pub const Input = extern struct {
    payload: ?*anyopaque,
    read: *const fn (
        payload: ?*anyopaque,
        byte_index: u32,
        position: Point,
        bytes_read: *u32,
    ) callconv(.c) [*]const u8,
    encoding: InputEncoding,
    decode: ?*const fn (string: [*]const u8, length: u32, code_point: *i32) callconv(.c) u32,
};

pub const ParseState = extern struct {
    payload: ?*anyopaque,
    current_byte_offset: u32,
    has_error: bool,
};

/// `progress_callback` returns true to end the parse: the parse gives null.
pub const ParseOptions = extern struct {
    payload: ?*anyopaque,
    progress_callback: ?*const fn (state: *ParseState) callconv(.c) bool,
};

pub const QueryCursorState = extern struct {
    payload: ?*anyopaque,
    current_byte_offset: u32,
};

/// `progress_callback` returns true to end the query: the cursor gives no more matches.
pub const QueryCursorOptions = extern struct {
    payload: ?*anyopaque,
    progress_callback: ?*const fn (state: *QueryCursorState) callconv(.c) bool,
};

pub extern fn ts_parser_new() ?*Parser;
pub extern fn ts_parser_delete(self: *Parser) void;
pub extern fn ts_parser_set_language(self: *Parser, language: *const Language) bool;
pub extern fn ts_parser_reset(self: *Parser) void;
pub extern fn ts_parser_parse_string(
    self: *Parser,
    old_tree: ?*const Tree,
    string: [*]const u8,
    length: u32,
) ?*Tree;
pub extern fn ts_parser_parse_with_options(
    self: *Parser,
    old_tree: ?*const Tree,
    input: Input,
    parse_options: ParseOptions,
) ?*Tree;
pub extern fn ts_tree_delete(self: *Tree) void;
pub extern fn ts_tree_root_node(self: *const Tree) Node;

pub extern fn ts_node_type(self: Node) [*:0]const u8;
pub extern fn ts_node_start_byte(self: Node) u32;
pub extern fn ts_node_end_byte(self: Node) u32;
pub extern fn ts_node_start_point(self: Node) Point;
pub extern fn ts_node_end_point(self: Node) Point;
pub extern fn ts_node_is_null(self: Node) bool;
pub extern fn ts_node_is_named(self: Node) bool;
pub extern fn ts_node_has_error(self: Node) bool;
pub extern fn ts_node_is_error(self: Node) bool;
pub extern fn ts_node_is_missing(self: Node) bool;
pub extern fn ts_node_is_extra(self: Node) bool;
pub extern fn ts_node_parent(self: Node) Node;
pub extern fn ts_node_child_count(self: Node) u32;
pub extern fn ts_node_child(self: Node, child_index: u32) Node;
pub extern fn ts_node_child_by_field_name(
    self: Node,
    field_name: [*]const u8,
    length: u32,
) Node;
pub extern fn ts_node_named_child_count(self: Node) u32;
pub extern fn ts_node_named_child(self: Node, child_index: u32) Node;
pub extern fn ts_node_prev_sibling(self: Node) Node;
pub extern fn ts_node_eq(self: Node, other: Node) bool;

pub extern fn ts_tree_cursor_new(node: Node) TreeCursor;
pub extern fn ts_tree_cursor_reset(self: *TreeCursor, node: Node) void;
pub extern fn ts_tree_cursor_delete(self: *TreeCursor) void;
pub extern fn ts_tree_cursor_current_node(self: *const TreeCursor) Node;
pub extern fn ts_tree_cursor_current_field_name(self: *const TreeCursor) ?[*:0]const u8;
pub extern fn ts_tree_cursor_goto_parent(self: *TreeCursor) bool;
pub extern fn ts_tree_cursor_goto_next_sibling(self: *TreeCursor) bool;
pub extern fn ts_tree_cursor_goto_first_child(self: *TreeCursor) bool;

pub extern fn ts_query_new(
    language: *const Language,
    source: [*]const u8,
    source_len: u32,
    error_offset: *u32,
    error_type: *QueryError,
) ?*Query;
pub extern fn ts_query_delete(self: *Query) void;
pub extern fn ts_query_capture_count(self: *const Query) u32;
pub extern fn ts_query_pattern_count(self: *const Query) u32;
pub extern fn ts_query_string_count(self: *const Query) u32;
pub extern fn ts_query_capture_name_for_id(
    self: *const Query,
    index: u32,
    length: *u32,
) [*]const u8;
pub extern fn ts_query_string_value_for_id(
    self: *const Query,
    index: u32,
    length: *u32,
) [*]const u8;
pub extern fn ts_query_predicates_for_pattern(
    self: *const Query,
    pattern_index: u32,
    step_count: *u32,
) [*]const PredicateStep;
pub extern fn ts_query_start_byte_for_pattern(self: *const Query, pattern_index: u32) u32;
pub extern fn ts_query_disable_pattern(self: *Query, pattern_index: u32) void;
pub extern fn ts_query_cursor_new() ?*QueryCursor;
pub extern fn ts_query_cursor_delete(self: *QueryCursor) void;
pub extern fn ts_query_cursor_exec(self: *QueryCursor, query: *const Query, node: Node) void;
pub extern fn ts_query_cursor_exec_with_options(
    self: *QueryCursor,
    query: *const Query,
    node: Node,
    query_options: ?*const QueryCursorOptions,
) void;
pub extern fn ts_query_cursor_next_match(self: *QueryCursor, match: *QueryMatch) bool;

pub const SymbolType = enum(c_int) { regular = 0, anonymous = 1, supertype = 2, auxiliary = 3, _ };

pub extern fn ts_language_abi_version(self: *const Language) u32;
pub extern fn ts_language_symbol_count(self: *const Language) u32;
pub extern fn ts_language_symbol_name(self: *const Language, symbol: u16) ?[*:0]const u8;
pub extern fn ts_language_symbol_type(self: *const Language, symbol: u16) SymbolType;
pub extern fn ts_node_symbol(self: Node) u16;
pub extern fn ts_tree_language(self: *const Tree) *const Language;

/// Number of node kinds (symbols) defined by `language`.
pub fn ts_language_node_kind_count(self: *const Language) u32 {
    return ts_language_symbol_count(self);
}

/// Name of node kind `id` in `language`, or null if out of bounds.
pub fn ts_language_node_kind_for_id(self: *const Language, id: u16) ?[*:0]const u8 {
    return ts_language_symbol_name(self, id);
}

/// Whether node kind `id` is a named syntax node (regular or supertype, not anonymous/auxiliary).
pub fn ts_language_node_kind_is_named(self: *const Language, id: u16) bool {
    return switch (ts_language_symbol_type(self, id)) {
        .regular, .supertype => true,
        .anonymous, .auxiliary, _ => false,
    };
}

/// The text of a node in `source`.
pub fn text(node: Node, source: []const u8) []const u8 {
    const start = ts_node_start_byte(node);
    const end = ts_node_end_byte(node);
    if (start > end or end > source.len) return "";
    return source[start..end];
}

/// The node's type name.
pub fn kind(node: Node) []const u8 {
    return std.mem.span(ts_node_type(node));
}

const std = @import("std");
