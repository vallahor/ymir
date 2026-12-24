//! Level 1 Universal Entities for unified `query{}` (zero tree-sitter grammars in model context).
//! Normalizes code, document, and config structures across all built-in grammars into clean,
//! consistent typed rows.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const TestBlocks = @import("test_blocks.zig");
const import_config = @import("import_config.zig");
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const Stop = @import("../search/stop.zig");

/// Closed set of repository/AST entities supported by unified `query{}`.
pub const RepoEntity = enum {
    // Code & filesystem entities
    files,
    symbols,
    calls,
    strings,
    comments,
    imports,
    refs,
    // Structured / doc / config entities
    headings,
    code_blocks,
    links,
    pairs,
    // Level 2 on-demand AST entity
    ast,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const raw = @typeInfo(RepoEntity).@"enum".field_names;
        var names: [raw.len][]const u8 = undefined;
        for (raw, 0..) |n, i| names[i] = n;
        const final = names;
        break :blk &final;
    };
};

pub fn is_repo_entity(name: []const u8) bool {
    return std.meta.stringToEnum(RepoEntity, name) != null;
}

pub const CommentKind = enum { doc, block, line };
pub const RefKind = enum { definition, call, use };
pub const PairKind = enum { string, number, boolean, null, object, array };
pub const ImportKind = enum {
    zig_import,
    import,
    export_from,
    require,
    /// `import("x")` of JS and TS, where the file is loaded when the call runs.
    dynamic,
    use,
    include,
    using,
};

pub const SymbolRow = struct {
    path: []const u8,
    line: u32,
    end_line: u32,
    name: []const u8,
    kind: Finder.DefKind,
    enclosing: []const u8,
    signature: []const u8,
    text: []const u8,
    test_block: ?bool = null,
};

pub const CallRow = struct {
    path: []const u8,
    line: u32,
    callee: []const u8,
    enclosing: []const u8,
    enclosing_type: []const u8 = "",
    text: []const u8,
    resolved_callee: []const u8 = "",
    /// The import that the callee comes from: the path of its file, or the bare name of a
    /// module (`ymui`), whose root file `build.zig` gives. "" for any other callee.
    resolved_path: []const u8 = "",
    /// In a test inside the file (`TestBlocks`); null: no syntax tree gave the row.
    test_block: ?bool = null,
    /// The first byte of the call in its source: `a().b()` and its `a()` have the same.
    start_byte: u32 = 0,
};

pub const StringRow = struct {
    path: []const u8,
    line: u32,
    value: []const u8,
    enclosing: []const u8,
    text: []const u8,
};

pub const CommentRow = struct {
    path: []const u8,
    line: u32,
    text: []const u8,
    enclosing: []const u8,
    kind: CommentKind,
};

pub const ImportRow = struct {
    path: []const u8,
    line: u32,
    target: []const u8,
    alias: []const u8,
    text: []const u8,
    kind: ImportKind = .import,
    test_block: ?bool = null,
};

pub const RefRow = struct {
    path: []const u8,
    line: u32,
    name: []const u8,
    enclosing: []const u8,
    enclosing_type: []const u8 = "",
    kind: RefKind,
    text: []const u8,
    test_block: ?bool = null,
    /// The first byte of the name in its source.
    start_byte: u32 = 0,
    /// True when the ref identifier is the right-hand member/field/property/scoped child of a
    /// member/scoped-access AST node (or a receiver-qualified call node).
    is_member: bool = false,
    /// Qualifier AST text immediately preceding the member access (e.g. `ymui`, `a.b`,
    /// `kit::sub`), or empty when bare or when the receiver is not a pure qualifier chain.
    qualifier: []const u8 = "",
};

pub const HeadingRow = struct {
    path: []const u8,
    line: u32,
    level: u32,
    text: []const u8,
    parent: []const u8,
};

pub const CodeBlockRow = struct {
    path: []const u8,
    line: u32,
    end_line: u32,
    lang: []const u8,
    text: []const u8,
    heading: []const u8,
};

pub const LinkRow = struct {
    path: []const u8,
    line: u32,
    text: []const u8,
    target: []const u8,
    heading: []const u8,
};

pub const PairRow = struct {
    path: []const u8,
    line: u32,
    key: []const u8,
    key_path: []const u8,
    value: []const u8,
    kind: PairKind,
};

pub const LangInfo = struct {
    id: []const u8,
    builtin: ?grammars.Builtin = null,
    is_zon: bool = false,
};

pub const SOURCE_BYTES_MAX: u32 = 16 << 20;
const NODES_MAX: u32 = 1_000_000;
const NODES_FILTERED_MAX: u32 = 2_000_000;
const ROWS_PER_FILE_MAX: u32 = 16_384;
const RECURSION_MAX: u32 = 64;

/// Receiver and leaf parts split from a qualified callee (`a.b.c` -> `a.b` + `c`, `ns::fn` -> `ns` + `fn`).
pub const CalleeParts = struct {
    receiver: []const u8,
    leaf: []const u8,
};

pub fn split_callee_parts(callee: []const u8) CalleeParts {
    const dot = std.mem.findScalarLast(u8, callee, '.');
    const colons = std.mem.findLast(u8, callee, "::");
    const single_colon = blk: {
        var idx: usize = callee.len;
        while (idx > 0) {
            idx -= 1;
            if (callee[idx] != ':') continue;
            const prev_colon = idx > 0 and callee[idx - 1] == ':';
            const next_colon = idx + 1 < callee.len and callee[idx + 1] == ':';
            if (!prev_colon and !next_colon) break :blk idx;
        }
        break :blk null;
    };
    var best_pos: ?usize = null;
    var sep_len: usize = 1;
    if (dot) |pos| {
        best_pos = pos;
        sep_len = 1;
    }
    if (colons) |pos| {
        if (best_pos == null or pos + 1 > best_pos.?) {
            best_pos = pos;
            sep_len = 2;
        }
    }
    if (single_colon) |pos| {
        if (best_pos == null or pos > best_pos.?) {
            best_pos = pos;
            sep_len = 1;
        }
    }
    if (std.mem.findLast(u8, callee, "->")) |pos| {
        if (best_pos == null or pos > best_pos.?) {
            best_pos = pos;
            sep_len = 2;
        }
    }
    if (best_pos) |pos| {
        return .{ .receiver = callee[0..pos], .leaf = callee[pos + sep_len ..] };
    }
    return .{ .receiver = "", .leaf = callee };
}

const FILE_ALIASES_MAX: usize = 256;
const ALIAS_HOPS_MAX: usize = 8;

/// What an alias stands for. `path` is set only for an import (see `CallRow.resolved_path`).
const AliasTarget = struct {
    name: []const u8,
    path: []const u8 = "",
    is_module: bool = false,
};

pub const FileAliasMap = struct {
    entries: std.hash_map.String(AliasTarget) = .empty,

    fn put_alias(
        self: *FileAliasMap,
        arena: Allocator,
        alias: []const u8,
        target: AliasTarget,
    ) Allocator.Error!void {
        if (alias.len == 0 or target.name.len == 0) return;
        if (target.path.len == 0 and !target.is_module) {
            if (std.mem.eql(u8, alias, target.name)) return;
            if (find_first_member_sep(target.name)) |sep| {
                if (std.mem.eql(u8, alias, target.name[0..sep])) {
                    if (self.entries.getPtr(alias)) |existing| {
                        existing.* = .{ .name = "" };
                    } else if (self.entries.count() < FILE_ALIASES_MAX) {
                        try self.entries.put(arena, alias, .{ .name = "" });
                    }
                    return;
                }
            }
        }
        if (self.entries.getPtr(alias)) |existing| {
            if (!std.mem.eql(u8, existing.name, target.name)) {
                existing.* = .{ .name = "" };
                return;
            }
            if (!std.mem.eql(u8, existing.path, target.path)) existing.path = "";
            if (existing.is_module != target.is_module) existing.is_module = false;
            return;
        }
        if (self.entries.count() >= FILE_ALIASES_MAX) return;
        try self.entries.put(arena, alias, target);
    }

    /// An import ends the hops: the names behind it belong to another file.
    fn resolve(
        self: *const FileAliasMap,
        arena: Allocator,
        callee: []const u8,
    ) Allocator.Error!AliasTarget {
        if (self.entries.count() == 0 or callee.len == 0) return .{ .name = callee };
        var current = callee;
        var seen_heads: [ALIAS_HOPS_MAX][]const u8 = undefined;
        var seen_len: usize = 0;
        var hop: usize = 0;
        while (hop < ALIAS_HOPS_MAX) : (hop += 1) {
            if (self.entries.get(current)) |exact| {
                if (exact.name.len == 0 or std.mem.eql(u8, exact.name, current)) {
                    return .{ .name = current, .path = exact.path, .is_module = exact.is_module };
                }
                if (exact.path.len > 0) return exact;
                for (seen_heads[0..seen_len]) |seen| {
                    if (std.mem.eql(u8, seen, current)) return .{ .name = callee };
                }
                seen_heads[seen_len] = current;
                seen_len += 1;
                current = exact.name;
                continue;
            }
            const sep_idx = find_first_member_sep(current) orelse break;
            const head = current[0..sep_idx];
            const mapped = self.entries.get(head) orelse break;
            if (mapped.name.len == 0 or std.mem.eql(u8, mapped.name, head)) {
                return .{ .name = current, .path = mapped.path };
            }
            for (seen_heads[0..seen_len]) |seen| {
                if (std.mem.eql(u8, seen, head)) return .{ .name = callee };
            }
            seen_heads[seen_len] = head;
            seen_len += 1;
            current = try std.mem.concat(arena, u8, &.{ mapped.name, current[sep_idx..] });
            if (mapped.path.len > 0) return .{ .name = current, .path = mapped.path };
        }
        return .{ .name = current };
    }
};

fn find_first_member_sep(s: []const u8) ?usize {
    for (s, 0..) |c, i| {
        if (c == '.' or c == ':') return i;
    }
    return null;
}

fn is_ident_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn is_ident_start(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn is_dotted_expr(s: []const u8) bool {
    if (s.len == 0 or !is_ident_start(s[0])) return false;
    var has_sep = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (is_ident_byte(c)) continue;
        if (c == '.') {
            if (i + 1 >= s.len or !is_ident_start(s[i + 1])) return false;
            has_sep = true;
            continue;
        }
        if (c == ':' and i + 1 < s.len and s[i + 1] == ':') {
            if (i + 2 >= s.len or !is_ident_start(s[i + 2])) return false;
            has_sep = true;
            i += 1;
            continue;
        }
        return false;
    }
    return has_sep;
}

fn is_ident_or_dotted(s: []const u8) bool {
    if (s.len == 0 or !is_ident_start(s[0])) return false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (is_ident_byte(c)) continue;
        if (c == '.') {
            if (i + 1 >= s.len or !is_ident_start(s[i + 1])) return false;
            continue;
        }
        if (c == ':' and i + 1 < s.len and s[i + 1] == ':') {
            if (i + 2 >= s.len or !is_ident_start(s[i + 2])) return false;
            i += 1;
            continue;
        }
        return false;
    }
    return true;
}

const QuotedCall = struct { arg: []const u8, member: []const u8 = "" };

fn extract_quoted_call(rhs: []const u8, prefix: []const u8) ?QuotedCall {
    if (!std.mem.startsWith(u8, rhs, prefix)) return null;
    const after = std.mem.trimStart(u8, rhs[prefix.len..], " \t");
    if (after.len < 3) return null;
    const open = after[0];
    var val: []const u8 = "";
    var rest: []const u8 = "";
    if (open == '(') {
        const inner = std.mem.trimStart(u8, after[1..], " \t");
        if (inner.len < 2) return null;
        const q = inner[0];
        if (q != '"' and q != '\'') return null;
        const close_q = std.mem.findScalarPos(u8, inner, 1, q) orelse return null;
        val = inner[1..close_q];
        const after_q = std.mem.trimStart(u8, inner[close_q + 1 ..], " \t");
        if (after_q.len == 0 or after_q[0] != ')') return null;
        rest = std.mem.trim(u8, after_q[1..], " \t");
    } else if (open == '"' or open == '\'') {
        const close_q = std.mem.findScalarPos(u8, after, 1, open) orelse return null;
        val = after[1..close_q];
        rest = std.mem.trim(u8, after[close_q + 1 ..], " \t");
    } else return null;
    if (val.len == 0) return null;
    if (rest.len == 0) return .{ .arg = val };
    if (rest[0] == '.' and rest.len > 1 and is_ident_or_dotted(rest[1..])) {
        return .{ .arg = val, .member = rest };
    }
    return null;
}

fn strip_trailing_comment_and_semi(raw: []const u8) []const u8 {
    var end = raw.len;
    if (std.mem.find(u8, raw, "//")) |idx| end = @min(end, idx);
    if (std.mem.find(u8, raw, "--")) |idx| end = @min(end, idx);
    return std.mem.trimEnd(u8, std.mem.trim(u8, raw[0..end], " \t\r"), ";");
}

fn resolve_import_module_name(arena: Allocator, file_path: []const u8, raw: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.endsWith(u8, raw, ".zig") and
        !std.mem.startsWith(u8, raw, "./") and
        !std.mem.startsWith(u8, raw, "../"))
    {
        return raw;
    }
    var segs: std.ArrayList([]const u8) = .empty;
    if (std.mem.findScalarLast(u8, file_path, '/')) |slash| {
        var dir_it = std.mem.splitScalar(u8, file_path[0..slash], '/');
        while (dir_it.next()) |seg| {
            if (seg.len > 0 and !std.mem.eql(u8, seg, ".")) try segs.append(arena, seg);
        }
    }
    var trimmed = raw;
    if (std.mem.endsWith(u8, trimmed, ".zig")) trimmed = trimmed[0 .. trimmed.len - 4];
    var rel_it = std.mem.splitScalar(u8, trimmed, '/');
    while (rel_it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0) _ = segs.pop();
            continue;
        }
        try segs.append(arena, seg);
    }
    if (segs.items.len > 1 and std.mem.eql(u8, segs.items[segs.items.len - 1], "root")) {
        _ = segs.pop();
    }
    if (segs.items.len == 0) return trimmed;
    return std.mem.join(arena, "/", segs.items);
}

/// The `CallRow.resolved_path` of `@import(raw)` in `file_path`.
fn import_path(
    arena: Allocator,
    file_path: []const u8,
    raw: []const u8,
) Allocator.Error![]const u8 {
    for ([_][]const u8{ "std", "builtin", "root" }) |name| {
        if (std.mem.eql(u8, raw, name)) return "";
    }
    if (!std.mem.endsWith(u8, raw, ".zig")) return raw;
    const dir = std.fs.path.dirnamePosix(file_path) orelse ".";
    return std.fs.path.resolveAllocPosix(arena, &.{ dir, raw });
}

fn file_module_name(arena: Allocator, file_path: []const u8) Allocator.Error![]const u8 {
    var segs: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, file_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        try segs.append(arena, seg);
    }
    if (segs.items.len == 0) return "";
    const last = segs.items[segs.items.len - 1];
    if (std.mem.findScalarLast(u8, last, '.')) |dot| {
        if (dot > 0) segs.items[segs.items.len - 1] = last[0..dot];
    }
    if (segs.items.len > 1) {
        const stem = segs.items[segs.items.len - 1];
        if (std.mem.eql(u8, stem, "root") or
            std.mem.eql(u8, stem, "mod") or
            std.mem.eql(u8, stem, "index") or
            std.mem.eql(u8, stem, "__init__"))
        {
            _ = segs.pop();
        }
    }
    return std.mem.join(arena, "/", segs.items);
}

fn record_import_alias(
    arena: Allocator,
    map: *FileAliasMap,
    file_path: []const u8,
    alias: []const u8,
    arg: []const u8,
    member: []const u8,
    is_relative: bool,
) Allocator.Error!void {
    if (is_relative) {
        const clean = try resolve_import_module_name(arena, file_path, arg);
        const path = try import_path(arena, file_path, arg);
        const name = if (member.len > 0)
            try std.mem.concat(arena, u8, &.{ clean, member })
        else
            clean;
        try map.put_alias(arena, alias, .{
            .name = name,
            .path = path,
            .is_module = member.len == 0,
        });
        return;
    }
    const has_folder = std.mem.findScalar(u8, arg, '/') != null;
    const name = if (member.len > 0)
        try std.mem.concat(arena, u8, &.{ arg, member })
    else
        arg;
    try map.put_alias(arena, alias, .{
        .name = name,
        .path = if (has_folder) arg else "",
        .is_module = member.len == 0,
    });
}

fn record_alias_rhs_fallback(
    arena: Allocator,
    map: *FileAliasMap,
    file_path: []const u8,
    alias: []const u8,
    rhs: []const u8,
    alias_rules: *const import_config.AliasRules,
) Allocator.Error!void {
    if (rhs.len == 0) return;
    for (alias_rules.import_calls) |call_name| {
        if (extract_quoted_call(rhs, call_name)) |call| {
            return record_import_alias(arena, map, file_path, alias, call.arg, call.member, false);
        }
    }
    for (alias_rules.relative_import_calls) |call_name| {
        if (extract_quoted_call(rhs, call_name)) |call| {
            return record_import_alias(arena, map, file_path, alias, call.arg, call.member, true);
        }
    }
    if (is_dotted_expr(rhs)) {
        try map.put_alias(arena, alias, .{ .name = rhs });
    }
}

const AstImportCall = struct {
    arg: []const u8,
    member: []const u8,
    is_relative: bool,
};

fn extract_ast_import_call(
    arena: Allocator,
    rhs_node: ts.Node,
    source: []const u8,
    alias_rules: *const import_config.AliasRules,
) Allocator.Error!?AstImportCall {
    const rhs_start = ts.ts_node_start_byte(rhs_node);
    const rhs_end = ts.ts_node_end_byte(rhs_node);
    var cur = rhs_node;
    var depth: usize = 0;
    while (depth < ALIAS_HOPS_MAX) : (depth += 1) {
        const k = ts.kind(cur);
        if (is_call_node(k) or slice_contains(alias_rules.import_call_nodes, k)) {
            const callee = callee_of(cur, k, source) orelse return null;
            const is_rel = slice_contains(alias_rules.relative_import_calls, callee);
            const is_imp = !is_rel and slice_contains(alias_rules.import_calls, callee);
            if (!is_rel and !is_imp) return null;
            const arg = (try first_string_child(arena, cur, source)) orelse return null;
            if (arg.len == 0) return null;
            const call_end = ts.ts_node_end_byte(cur);
            if (call_end > rhs_end or rhs_end > source.len) return null;
            const member = std.mem.trim(u8, source[call_end..rhs_end], " \t\r\n");
            if (member.len > 0 and
                (member[0] != '.' or member.len < 2 or !is_ident_or_dotted(member[1..])))
            {
                return null;
            }
            return .{ .arg = arg, .member = member, .is_relative = is_rel };
        }
        if (ts.ts_node_named_child_count(cur) == 0) break;
        const first = ts.ts_node_named_child(cur, 0);
        if (ts.ts_node_start_byte(first) != rhs_start) break;
        cur = first;
    }
    return null;
}

fn kind_matches_any_substring(kind: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (needle.len > 0 and std.mem.find(u8, kind, needle) != null) return true;
    }
    return false;
}

fn unwrap_single_ident(node: ts.Node, source: []const u8) ?[]const u8 {
    var cur = node;
    for (0..2) |_| {
        if (is_name_leaf(cur)) {
            const text = ts.text(cur, source);
            if (text.len > 0 and is_ident_start(text[0])) return text;
            return null;
        }
        if (ts.ts_node_named_child_count(cur) != 1) return null;
        if (!std.mem.endsWith(u8, ts.kind(cur), "_list")) return null;
        cur = ts.ts_node_named_child(cur, 0);
    }
    return null;
}

const AliasBinding = struct { alias: []const u8, rhs_node: ts.Node };

fn extract_alias_binding(
    node: ts.Node,
    source: []const u8,
    alias_rules: *const import_config.AliasRules,
    cursor: *ts.TreeCursor,
) ?AliasBinding {
    if (ts.ts_node_child_count(node) < 3) return null;

    // One cursor for the whole walk: a new cursor allocates its stack again for each node.
    ts.ts_tree_cursor_reset(cursor, node);
    if (!ts.ts_tree_cursor_goto_first_child(cursor)) return null;

    var eq_start: u32 = 0;
    var eq_end: u32 = 0;
    var found_eq = false;
    var fallback_lhs: ?[]const u8 = null;
    var fallback_rhs: ?ts.Node = null;
    var has_kw_after_eq = false;

    while (true) {
        const ch = ts.ts_tree_cursor_current_node(cursor);
        const is_named = ts.ts_node_is_named(ch);
        if (!found_eq) {
            if (!is_named) {
                const tok = ts.text(ch, source);
                if (std.mem.eql(u8, tok, "=") or std.mem.eql(u8, tok, ":=")) {
                    eq_start = ts.ts_node_start_byte(ch);
                    eq_end = ts.ts_node_end_byte(ch);
                    found_eq = true;
                }
            } else if (fallback_lhs == null) {
                fallback_lhs = unwrap_single_ident(ch, source);
            }
        } else {
            if (!is_named) {
                const tok = ts.text(ch, source);
                if (tok.len > 0 and is_ident_start(tok[0])) {
                    has_kw_after_eq = true;
                    break;
                }
            } else {
                fallback_rhs = ch;
                break;
            }
        }
        if (!ts.ts_tree_cursor_goto_next_sibling(cursor)) break;
    }

    if (!found_eq or has_kw_after_eq) return null;
    if (kind_matches_any_substring(ts.kind(node), alias_rules.non_alias_node_substrings)) {
        return null;
    }
    const parent = ts.ts_node_parent(node);
    if (!ts.ts_node_is_null(parent) and
        kind_matches_any_substring(ts.kind(parent), alias_rules.non_alias_parent_substrings))
    {
        return null;
    }

    const lhs_name = blk: {
        const lhs_fields = [_][]const u8{ "name", "pattern", "declarator", "left" };
        for (lhs_fields) |field| {
            const ch = ts.ts_node_child_by_field_name(node, field.ptr, @intCast(field.len));
            if (!ts.ts_node_is_null(ch) and ts.ts_node_end_byte(ch) <= eq_start) {
                break :blk unwrap_single_ident(ch, source);
            }
        }
        break :blk fallback_lhs;
    } orelse return null;

    var rhs_node = blk: {
        const rhs_fields = [_][]const u8{ "value", "right", "initializer" };
        for (rhs_fields) |field| {
            const ch = ts.ts_node_child_by_field_name(node, field.ptr, @intCast(field.len));
            if (!ts.ts_node_is_null(ch) and ts.ts_node_start_byte(ch) >= eq_end) {
                break :blk ch;
            }
        }
        break :blk fallback_rhs;
    } orelse return null;

    if (std.mem.endsWith(u8, ts.kind(rhs_node), "_list")) {
        if (ts.ts_node_named_child_count(rhs_node) != 1) return null;
        rhs_node = ts.ts_node_named_child(rhs_node, 0);
    }
    return .{ .alias = lhs_name, .rhs_node = rhs_node };
}

fn collect_file_alias(
    arena: Allocator,
    map: *FileAliasMap,
    file_path: []const u8,
    source: []const u8,
    node: ts.Node,
    alias_rules: *const import_config.AliasRules,
    cursor: *ts.TreeCursor,
) Allocator.Error!void {
    const binding = extract_alias_binding(node, source, alias_rules, cursor) orelse return;
    if (try extract_ast_import_call(arena, binding.rhs_node, source, alias_rules)) |imp| {
        try record_import_alias(
            arena,
            map,
            file_path,
            binding.alias,
            imp.arg,
            imp.member,
            imp.is_relative,
        );
    } else {
        const rhs_text = std.mem.trim(u8, ts.text(binding.rhs_node, source), " \t\r\n");
        if (is_dotted_expr(rhs_text)) {
            try map.put_alias(arena, binding.alias, .{ .name = rhs_text });
        }
    }
}

fn extract_file_aliases_from_tree(
    arena: Allocator,
    file_path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    alias_rules: *const import_config.AliasRules,
) Allocator.Error!FileAliasMap {
    var map: FileAliasMap = .{};
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var child_cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&child_cursor);
    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and map.entries.count() < FILE_ALIASES_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        try collect_file_alias(arena, &map, file_path, source, node, alias_rules, &child_cursor);
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return map;
}

fn extract_file_aliases_fallback(
    arena: Allocator,
    file_path: []const u8,
    source: []const u8,
    alias_rules: *const import_config.AliasRules,
) Allocator.Error!FileAliasMap {
    var map: FileAliasMap = .{};
    var pos: usize = 0;
    while (pos < source.len and map.entries.count() < FILE_ALIASES_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        pos = if (nl < source.len) nl + 1 else source.len;
        if (line.len < 8) continue;
        if (std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "--") or line[0] == '#') {
            continue;
        }
        const rest = blk: {
            if (std.mem.startsWith(u8, line, "local ")) break :blk std.mem.trimStart(u8, line[6..], " \t");
            if (std.mem.startsWith(u8, line, "const ")) break :blk std.mem.trimStart(u8, line[6..], " \t");
            if (std.mem.startsWith(u8, line, "pub const ")) break :blk std.mem.trimStart(u8, line[10..], " \t");
            break :blk null;
        } orelse continue;
        var id_end: usize = 0;
        while (id_end < rest.len and is_ident_byte(rest[id_end])) : (id_end += 1) {}
        if (id_end == 0 or !is_ident_start(rest[0])) continue;
        const alias = rest[0..id_end];
        const after_id = std.mem.trimStart(u8, rest[id_end..], " \t");
        if (after_id.len < 2 or after_id[0] != '=' or after_id[1] == '=') continue;
        const rhs = strip_trailing_comment_and_semi(after_id[1..]);
        try record_alias_rhs_fallback(arena, &map, file_path, alias, rhs, alias_rules);
    }
    return map;
}

fn extract_file_aliases(
    arena: Allocator,
    file_path: []const u8,
    source: []const u8,
    tree: ?*const ts.Tree,
    alias_rules: *const import_config.AliasRules,
) Allocator.Error!FileAliasMap {
    if (tree) |t| return extract_file_aliases_from_tree(arena, file_path, source, t, alias_rules);
    return extract_file_aliases_fallback(arena, file_path, source, alias_rules);
}

/// Whether `wanted` names the callee `candidate`: the same text, or a plain name that is the
/// last member of it (`foo` for `mod.foo`, `ns::foo` and `ptr->foo`).
pub fn names_callee(candidate: []const u8, wanted: []const u8) bool {
    if (std.mem.eql(u8, candidate, wanted)) return true;
    if (wanted.len == 0 or std.mem.findAny(u8, wanted, ".:>") != null) return false;
    if (!std.mem.endsWith(u8, candidate, wanted)) return false;
    const before = candidate[0 .. candidate.len - wanted.len];
    return std.mem.endsWith(u8, before, ".") or std.mem.endsWith(u8, before, ":") or
        std.mem.endsWith(u8, before, "->");
}

/// Optional pushdown filter for `extract_refs_filtered` / `extract_calls_filtered`.
/// Filtering before `rows.append` avoids saturating `ROWS_PER_FILE_MAX` on unrelated
/// identifiers in large files.
pub const NameFilter = struct {
    names: []const []const u8 = &.{},
    prefixes: []const []const u8 = &.{},
    receivers: []const []const u8 = &.{},
    receiver_prefixes: []const []const u8 = &.{},
    leaves: []const []const u8 = &.{},
    /// When true, `mod.foo` and `ns::foo` also match a plain wanted name `foo`.
    suffix_match: bool = false,
    /// Optional O(1) lookup sets populated by callers when `names`/`leaves` has >= 8 items.
    name_set: ?*const std.hash_map.String(void) = null,
    /// Optional small per-file supplement checked alongside `name_set` without copying it.
    extra_name_set: ?*const std.hash_map.String(void) = null,
    leaf_set: ?*const std.hash_map.String(void) = null,

    pub fn active(self: NameFilter) bool {
        return self.names.len > 0 or
            self.prefixes.len > 0 or
            self.receivers.len > 0 or
            self.receiver_prefixes.len > 0 or
            self.leaves.len > 0;
    }

    pub fn matches(self: NameFilter, candidate: []const u8) bool {
        if (self.names.len > 0) {
            if (!self.suffix_match) {
                if (self.name_set != null or self.extra_name_set != null) {
                    const in_base = if (self.name_set) |ns| ns.contains(candidate) else false;
                    const in_extra = if (self.extra_name_set) |es|
                        es.contains(candidate)
                    else
                        false;
                    if (!in_base and !in_extra) return false;
                } else {
                    var ok = false;
                    for (self.names) |wanted| {
                        if (std.mem.eql(u8, candidate, wanted)) {
                            ok = true;
                            break;
                        }
                    }
                    if (!ok) return false;
                }
            } else {
                var ok = false;
                for (self.names) |wanted| {
                    if (names_callee(candidate, wanted)) {
                        ok = true;
                        break;
                    }
                }
                if (!ok) return false;
            }
        }
        if (self.prefixes.len > 0) {
            var ok = false;
            for (self.prefixes) |pref| {
                if (std.mem.startsWith(u8, candidate, pref)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) return false;
        }
        if (self.receivers.len > 0 or self.receiver_prefixes.len > 0 or self.leaves.len > 0) {
            const parts = split_callee_parts(candidate);
            if (self.receivers.len > 0) {
                var ok = false;
                for (self.receivers) |r| {
                    if (std.mem.eql(u8, parts.receiver, r)) {
                        ok = true;
                        break;
                    }
                }
                if (!ok) return false;
            }
            if (self.receiver_prefixes.len > 0) {
                var ok = false;
                for (self.receiver_prefixes) |rp| {
                    if (std.mem.startsWith(u8, parts.receiver, rp)) {
                        ok = true;
                        break;
                    }
                }
                if (!ok) return false;
            }
            if (self.leaves.len > 0) {
                if (self.leaf_set) |ls| {
                    if (!ls.contains(parts.leaf)) return false;
                } else {
                    var ok = false;
                    for (self.leaves) |l| {
                        if (std.mem.eql(u8, parts.leaf, l)) {
                            ok = true;
                            break;
                        }
                    }
                    if (!ok) return false;
                }
            }
        }
        return true;
    }
};

const SPECIAL_EXTENSIONS = std.StaticStringMap(enum { zon }).initComptime(.{
    .{ "zon", .zon },
});

fn is_zon_ext(ext: []const u8) bool {
    if (ext.len != 3) return false;
    var buf: [3]u8 = undefined;
    for (ext, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return SPECIAL_EXTENSIONS.has(&buf);
}

/// Returns a grammar install hint if `path` matches a downloadable (non-builtin) grammar.
pub fn missing_grammar_hint(path: []const u8) ?[]const u8 {
    const known = grammars.known_of_path(path) orelse return null;
    return switch (known) {
        .builtin => null,
        .download => |d| grammars.missing_install_hint(d),
    };
}

const FALLBACK_LANG_BY_EXT = std.StaticStringMap([]const u8).initComptime(.{
    .{ "ex", "elixir" },
    .{ "exs", "elixir" },
    .{ "dart", "dart" },
    .{ "hs", "haskell" },
    .{ "lhs", "haskell" },
    .{ "scala", "scala" },
    .{ "clj", "clojure" },
    .{ "cljs", "clojure" },
    .{ "cljc", "clojure" },
    .{ "edn", "clojure" },
    .{ "erl", "erlang" },
    .{ "hrl", "erlang" },
    .{ "ml", "ocaml" },
    .{ "mli", "ocaml" },
    .{ "nim", "nim" },
    .{ "jl", "julia" },
    .{ "sol", "solidity" },
    .{ "proto", "protobuf" },
    .{ "sql", "sql" },
    .{ "nix", "nix" },
    .{ "vue", "vue" },
    .{ "svelte", "svelte" },
    .{ "fsx", "fsharp" },
    .{ "fsi", "fsharp" },
    .{ "groovy", "groovy" },
    .{ "gradle", "groovy" },
    .{ "r", "r" },
});

const FALLBACK_LANG_ALIASES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "kt", "kotlin" },
    .{ "kts", "kotlin" },
    .{ "pl", "perl" },
    .{ "pm", "perl" },
});

fn fallback_lang_for_ext(ext: []const u8) []const u8 {
    const trimmed = if (ext.len > 0 and ext[0] == '.') ext[1..] else ext;
    if (trimmed.len == 0 or trimmed.len > 16) return "";
    var buf: [16]u8 = undefined;
    const lower = buf[0..trimmed.len];
    std.ascii.lowerString(lower, trimmed);
    return FALLBACK_LANG_BY_EXT.get(lower) orelse "";
}

/// Resolves a user-supplied fallback language alias or extension (e.g. "ex" -> "elixir",
/// "kt" -> "kotlin", "cljc" -> "clojure") to its canonical language id.
pub fn fallback_lang_for_name(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > 16) return null;
    var buf: [16]u8 = undefined;
    const trimmed = if (name[0] == '.') name[1..] else name;
    if (trimmed.len == 0) return null;
    const lower = buf[0..trimmed.len];
    std.ascii.lowerString(lower, trimmed);
    return FALLBACK_LANG_ALIASES.get(lower) orelse FALLBACK_LANG_BY_EXT.get(lower);
}

/// Resolves canonical language id and built-in grammar for a file path.
pub fn language_for_path(path: []const u8) LangInfo {
    const ext = grammars.extension_of(path);
    if (is_zon_ext(ext)) {
        return .{ .id = "zon", .builtin = .zig, .is_zon = true };
    }
    if (grammars.known_of_path(path)) |known| {
        return switch (known) {
            .builtin => |b| .{ .id = @tagName(b), .builtin = b },
            .download => |d| .{ .id = @tagName(d), .builtin = null },
        };
    }
    const fb_id = fallback_lang_for_ext(ext);
    if (fb_id.len > 0) return .{ .id = fb_id, .builtin = null };
    return .{ .id = "", .builtin = null };
}

/// Resolves a user-supplied `lang` filter (e.g. "zig", "zon", "ts", "js", "md", "yml")
/// to a built-in grammar if available.
pub fn builtin_for_lang_name(name: []const u8) ?grammars.Builtin {
    if (is_zon_ext(name)) return .zig;
    if (grammars.known_of_id(name)) |known| {
        return switch (known) {
            .builtin => |b| b,
            .download => null,
        };
    }
    if (grammars.known_of_extension(name)) |known| {
        return switch (known) {
            .builtin => |b| b,
            .download => null,
        };
    }
    return null;
}

const ParseWatch = struct {
    stop: Stop,
    ended: ?Stop.Error = null,

    fn parse_progress(state: *ts.ParseState) callconv(.c) bool {
        const watch: *ParseWatch = @ptrCast(@alignCast(state.payload.?));
        watch.stop.check() catch |err| {
            watch.ended = err;
            return true;
        };
        return false;
    }
};

fn read_input(
    payload: ?*anyopaque,
    byte_index: u32,
    _: ts.Point,
    bytes_read: *u32,
) callconv(.c) [*]const u8 {
    const source: *const []const u8 = @ptrCast(@alignCast(payload.?));
    const start = @min(byte_index, source.len);
    bytes_read.* = @intCast(source.len - start);
    return source.ptr + start;
}

/// Parses `source` with `builtin` grammar. Caller must `ts.ts_tree_delete(tree)`.
pub fn parse_tree(builtin: grammars.Builtin, source: []const u8) ?*ts.Tree {
    return parse_tree_with_stop(builtin, source, null);
}

/// Parses `source` with `builtin` grammar and an optional deadline/cancellation `Stop`.
/// Caller must `ts.ts_tree_delete(tree)`. A loop over many files keeps one `ReusedParser`
/// per thread instead: this call makes and deletes a parser each time.
pub fn parse_tree_with_stop(
    builtin: grammars.Builtin,
    source: []const u8,
    stop: ?Stop,
) ?*ts.Tree {
    var reused: ReusedParser = .{};
    defer reused.deinit();
    return reused.parse(builtin, source, stop);
}

/// One tree-sitter parser that one thread keeps across the files it parses: made on the
/// first parse, switched to each file's grammar, and deleted by `deinit`.
pub const ReusedParser = struct {
    parser: ?*ts.Parser = null,
    /// The grammar the parser holds; null: none yet, or the last switch failed.
    language: ?*const ts.Language = null,

    pub fn deinit(reused: *ReusedParser) void {
        if (reused.parser) |parser| ts.ts_parser_delete(parser);
        reused.* = undefined;
    }

    /// The tree of `source` with `builtin` grammar; null: too large, no parser, the grammar
    /// does not load, or `stop` ended the parse. Caller must `ts.ts_tree_delete(tree)`.
    pub fn parse(
        reused: *ReusedParser,
        builtin: grammars.Builtin,
        source: []const u8,
        stop: ?Stop,
    ) ?*ts.Tree {
        if (source.len > SOURCE_BYTES_MAX) return null;
        const parser = reused.parser orelse made: {
            const made = ts.ts_parser_new() orelse return null;
            reused.parser = made;
            break :made made;
        };
        const lang = grammars.builtin_grammar(builtin).language;
        if (reused.language != lang) {
            reused.language = null;
            if (!ts.ts_parser_set_language(parser, lang)) return null;
            reused.language = lang;
        }
        // A parse that a stop ended keeps its state to resume; each file starts clean.
        ts.ts_parser_reset(parser);
        const s = stop orelse {
            return ts.ts_parser_parse_string(parser, null, source.ptr, @intCast(source.len));
        };
        var watch: ParseWatch = .{ .stop = s };
        var src = source;
        const input: ts.Input = .{
            .payload = @ptrCast(&src),
            .read = read_input,
            .encoding = .utf8,
            .decode = null,
        };
        return ts.ts_parser_parse_with_options(
            parser,
            null,
            input,
            .{ .payload = &watch, .progress_callback = ParseWatch.parse_progress },
        );
    }
};

/// The tests inside the file `path`, by the grammar of its name.
pub fn test_blocks_of(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
) Allocator.Error!TestBlocks {
    const builtin = language_for_path(path).builtin orelse return .without_tree(null);
    return .find(arena, builtin, tree, source);
}

/// Sets `test_block` of rows that the line scan gave.
fn mark_without_tree(comptime RowType: type, path: []const u8, rows: []RowType) void {
    const blocks: TestBlocks = .without_tree(language_for_path(path).builtin);
    for (rows) |*row| row.test_block = blocks.at(row.line);
}

/// Converts `Finder.Def` list into normalized `SymbolRow` slices.
pub fn extract_symbols(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    defs: []const Finder.Def,
    blocks: TestBlocks,
) Allocator.Error![]const SymbolRow {
    if (defs.len == 0) return &.{};
    const tests: TestBlocks = if (blocks.known)
        blocks
    else
        .without_tree(language_for_path(path).builtin);
    const line_index = try LineIndex.build(arena, source);
    var rows: std.ArrayList(SymbolRow) = .empty;
    try rows.ensureTotalCapacity(arena, defs.len);
    for (defs) |def| {
        const sig = if (def.signature.len > 0) def.signature else line_index.line_text(def.first);
        rows.appendAssumeCapacity(.{
            .path = path,
            .line = decl_line_indexed(&line_index, def),
            .end_line = def.last,
            .name = def.name,
            .kind = def.kind,
            .enclosing = def.parent,
            .signature = sig,
            .text = sig,
            .test_block = tests.at(decl_line_indexed(&line_index, def)),
        });
    }
    return rows.items;
}

/// Extracts normalized function/method call rows across all built-in code grammars.
pub fn extract_calls(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const CallRow {
    return extract_calls_filtered(arena, path, source, tree, defs, .{});
}

pub const CallsExtract = struct {
    rows: []const CallRow,
    truncated: bool,
};

/// Extracts normalized function/method call rows, pushing `filter` into the AST walk.
pub fn extract_calls_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
) Allocator.Error![]const CallRow {
    return (try extract_calls_filtered_status(arena, path, source, tree, defs, filter)).rows;
}

/// Extracts normalized function/method call rows and reports whether a per-file cap stopped the walk.
pub fn extract_calls_filtered_status(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
) Allocator.Error!CallsExtract {
    return extract_calls_with_config(arena, path, source, tree, defs, filter, null);
}

/// Extracts normalized function/method call rows using optional runtime alias rules from `config`.
pub fn extract_calls_with_config(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
    config: ?*const import_config.ImportConfig,
) Allocator.Error!CallsExtract {
    const alias_rules = if (config) |cfg|
        &cfg.alias_rules
    else
        &import_config.DEFAULT_CONFIG.alias_rules;
    const aliases = try extract_file_aliases(arena, path, source, tree, alias_rules);
    return extract_calls_with_aliases(arena, path, source, tree, defs, filter, &aliases);
}

/// The call rows of a file with the aliases that `walk_into_facts` found: a caller that has the
/// facts of the file does not walk the tree again for its aliases.
pub fn extract_calls_with_aliases(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
    aliases: *const FileAliasMap,
) Allocator.Error!CallsExtract {
    var rows: std.ArrayList(CallRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var enc: EnclosingCursor = .init(defs);
    const blocks = try test_blocks_of(arena, path, source, tree);
    const file_mod = try file_module_name(arena, path);
    var local_top_fns: std.hash_map.String(void) = .empty;
    if (file_mod.len > 0 and defs.len > 0) {
        for (defs) |d| {
            if (d.parent.len == 0 and (d.kind == .function or d.kind == .method) and d.name.len > 0) {
                try local_top_fns.put(arena, d.name, {});
            }
        }
    }

    const nodes_limit = if (filter.active()) NODES_FILTERED_MAX else NODES_MAX;
    var visited: u32 = 0;
    walk: while (visited < nodes_limit and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        if (is_call_node(k)) {
            if (callee_of(node, k, source)) |callee| {
                if (filter.matches(callee)) {
                    const start_line = ts.ts_node_start_point(node).row + 1;
                    const target = try aliases.resolve(arena, callee);
                    var resolved = target.name;
                    if (local_top_fns.count() > 0 and
                        std.mem.eql(u8, resolved, callee) and
                        find_first_member_sep(resolved) == null and
                        std.mem.findScalar(u8, resolved, '/') == null and
                        local_top_fns.contains(resolved))
                    {
                        resolved = try std.mem.concat(arena, u8, &.{ file_mod, ".", resolved });
                    }
                    const enc_info = enc.lookup_info(start_line);
                    try rows.append(arena, .{
                        .path = path,
                        .line = start_line,
                        .callee = callee,
                        .enclosing = enc_info.name,
                        .enclosing_type = enc_info.enclosing_type,
                        .text = line_text_at_byte(source, ts.ts_node_start_byte(node)),
                        .resolved_callee = resolved,
                        .resolved_path = target.path,
                        .test_block = blocks.at(start_line),
                        .start_byte = ts.ts_node_start_byte(node),
                    });
                }
            }
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    const truncated = visited >= nodes_limit or rows.items.len >= ROWS_PER_FILE_MAX;
    return .{ .rows = rows.items, .truncated = truncated };
}

/// Extracts normalized string literal rows (`value` unquoted, `text` raw).
pub fn extract_strings(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const StringRow {
    var rows: std.ArrayList(StringRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var enc: EnclosingCursor = .init(defs);

    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        var descend = true;
        if (is_string_node(k)) {
            descend = false;
            const raw = ts.text(node, source);
            if (raw.len > 0) {
                const start_line = ts.ts_node_start_point(node).row + 1;
                try rows.append(arena, .{
                    .path = path,
                    .line = start_line,
                    .value = try unquote_string(arena, raw),
                    .enclosing = enc.lookup(start_line),
                    .text = raw,
                });
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts normalized comment rows (`kind`: doc, block, line).
pub fn extract_comments(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const CommentRow {
    var rows: std.ArrayList(CommentRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var enc: EnclosingCursor = .init(defs);

    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        var descend = true;
        if (std.mem.find(u8, k, "comment") != null) {
            descend = false;
            const raw = std.mem.trim(u8, ts.text(node, source), " \t\r\n");
            if (raw.len > 0) {
                const start_line = ts.ts_node_start_point(node).row + 1;
                try rows.append(arena, .{
                    .path = path,
                    .line = start_line,
                    .text = raw,
                    .enclosing = enc.lookup(start_line),
                    .kind = classify_comment(k, raw),
                });
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts normalized import / include / use / require rows across built-in grammars.
pub fn extract_imports(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    builtin: grammars.Builtin,
) Allocator.Error![]const ImportRow {
    return extract_imports_with_config(arena, path, source, tree, builtin, null);
}

/// Extracts normalized import rows using a preloaded `ImportConfig` (for runtime-overridable
/// alias rules without per-file ZON parsing).
pub fn extract_imports_with_config(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    builtin: grammars.Builtin,
    config: ?*const import_config.ImportConfig,
) Allocator.Error![]const ImportRow {
    var rows: std.ArrayList(ImportRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    const blocks: TestBlocks = try .find(arena, builtin, tree, source);
    const alias_rule: ?import_config.LangRule = if (config) |cfg|
        cfg.get(@tagName(builtin))
    else
        import_config.ImportConfig.default_rule(@tagName(builtin));

    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        const rule_ptr: ?*const import_config.LangRule = if (alias_rule) |*r| r else null;
        if (try extract_import_node(arena, path, source, node, k, builtin, rule_ptr)) |found| {
            var row = found;
            if (alias_rule) |*rule| {
                if (row.alias.len == 0) apply_import_alias_rule(node, source, &row, rule);
                row.target = normalize_import_target(row.target, rule);
            }
            row.test_block = blocks.at(row.line);
            try rows.append(arena, row);
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Result of import extraction reporting whether the line/text fallback ran.
pub const ImportsFallbackResult = struct {
    rows: []const ImportRow,
    used_fallback: bool,
    parse_failed: bool = false,
};
/// Extracts bounded imports across languages using Tree-sitter when a built-in grammar
/// is available and falling back to line-based extraction otherwise, reporting whether
/// fallback extraction was used.
pub fn extract_imports_with_fallback_info(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    stop: ?Stop,
) Allocator.Error!ImportsFallbackResult {
    var parser: ReusedParser = .{};
    defer parser.deinit();
    return extract_imports_with_parser(arena, &parser, path, source, null, stop);
}

pub fn extract_imports_with_parser(
    arena: Allocator,
    parser: *ReusedParser,
    path: []const u8,
    source: []const u8,
    config: ?*const import_config.ImportConfig,
    stop: ?Stop,
) Allocator.Error!ImportsFallbackResult {
    const bounded = if (source.len > SOURCE_BYTES_MAX) source[0..SOURCE_BYTES_MAX] else source;
    const info = language_for_path(path);
    var parse_failed = false;
    if (info.builtin) |builtin| {
        if (parser.parse(builtin, bounded, stop)) |tree| {
            defer ts.ts_tree_delete(tree);
            return .{
                .rows = try extract_imports_with_config(
                    arena,
                    path,
                    bounded,
                    tree,
                    builtin,
                    config,
                ),
                .used_fallback = false,
                .parse_failed = false,
            };
        }
        parse_failed = true;
    }
    return .{
        .rows = try fallback_extract_imports(arena, path, bounded),
        .used_fallback = true,
        .parse_failed = parse_failed,
    };
}

/// Extracts bounded imports across languages using Tree-sitter when a built-in grammar
/// is available and falling back to line-based extraction otherwise.
pub fn extract_imports_with_fallback(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    stop: ?Stop,
) Allocator.Error![]const ImportRow {
    return (try extract_imports_with_fallback_info(arena, path, source, stop)).rows;
}
/// A name that an import binds in its file: `import { other as o }` gives the name `o` with
/// the original `other`. The name "" stands for all names of the file: `#include "kit.h"`.
pub const Binding = struct {
    name: []const u8,
    original: []const u8,
    /// The index of the import in `IntoFacts.imports`.
    import: u32,
};

/// A name that a declaration gives a type: `ctx` of `ctx: *const kit.Context`.
pub const TypedName = struct {
    name: []const u8,
    /// The type as written, and as the aliases of the file resolve it (`CallRow.resolved_*`).
    type_name: []const u8,
    resolved_type: []const u8,
    resolved_path: []const u8,
    line: u32,
    start_byte: u32 = 0,
    scope_end_line: u32 = 0,
    scope_end_byte: u32 = 0,
};

/// What `symbols{into=...}` reads of one file besides its rows.
pub const FileAlias = struct {
    name: []const u8,
    raw: []const u8 = "",
    resolved: []const u8,
    resolved_path: []const u8 = "",
    is_module: bool = false,
};

pub const IntoFacts = struct {
    imports: []const ImportRow = &.{},
    bindings: []const Binding = &.{},
    typed: []const TypedName = &.{},
    aliases: []const FileAlias = &.{},
};

const DECLARATION_DEPTH_MAX: u32 = 8;
/// The imports, the bindings and the aliases of a file, from one walk of its tree.
pub const IntoWalk = struct {
    imports: []const ImportRow = &.{},
    bindings: []const Binding = &.{},
    aliases: FileAliasMap = .{},
};

/// The imports of a file with the names that they bind, and the names that `type_nodes` (the
/// `@type` captures of its highlight query) give a type.
pub fn extract_into_facts(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    builtin: grammars.Builtin,
    type_nodes: []const ts.Node,
    config: ?*const import_config.ImportConfig,
) Allocator.Error!IntoFacts {
    const walk = try walk_into_facts(arena, path, source, tree, builtin, config);
    return finish_into_facts(arena, source, &walk, type_nodes);
}

/// The walk part of `extract_into_facts`. A caller keeps it to give its aliases to
/// `extract_calls_with_aliases`, then calls `finish_into_facts`.
pub fn walk_into_facts(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    builtin: grammars.Builtin,
    config: ?*const import_config.ImportConfig,
) Allocator.Error!IntoWalk {
    var imports: std.ArrayList(ImportRow) = .empty;
    var bindings: std.ArrayList(Binding) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    const alias_rule: ?import_config.LangRule = if (config) |cfg|
        cfg.get(@tagName(builtin))
    else
        import_config.ImportConfig.default_rule(@tagName(builtin));
    const rule_ptr: ?*const import_config.LangRule = if (alias_rule) |*r| r else null;
    const alias_rules = if (config) |cfg|
        &cfg.alias_rules
    else
        &import_config.DEFAULT_CONFIG.alias_rules;
    // One walk gives the imports and the aliases: the same rows as one walk for each.
    var aliases: FileAliasMap = .{};
    var child_cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&child_cursor);
    var visited: u32 = 0;
    walk: while (visited < NODES_MAX) : (visited += 1) {
        const imports_open = imports.items.len < ROWS_PER_FILE_MAX;
        const aliases_open = aliases.entries.count() < FILE_ALIASES_MAX;
        if (!imports_open and !aliases_open) break;
        const node = ts.ts_tree_cursor_current_node(&cursor);
        if (imports_open) {
            if (try extract_import_node(
                arena,
                path,
                source,
                node,
                ts.kind(node),
                builtin,
                rule_ptr,
            )) |found| {
                var row = found;
                if (rule_ptr) |rule| {
                    if (row.alias.len == 0) apply_import_alias_rule(node, source, &row, rule);
                    row.target = normalize_import_target(row.target, rule);
                }
                const index: u32 = @intCast(imports.items.len);
                try imports.append(arena, row);
                try bind_import(arena, source, node, row, index, &bindings);
            }
        }
        if (aliases_open) {
            try collect_file_alias(arena, &aliases, path, source, node, alias_rules, &child_cursor);
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return .{ .imports = imports.items, .bindings = bindings.items, .aliases = aliases };
}

/// The facts of `walk` with the names that `type_nodes` give a type.
pub fn finish_into_facts(
    arena: Allocator,
    source: []const u8,
    walk: *const IntoWalk,
    type_nodes: []const ts.Node,
) Allocator.Error!IntoFacts {
    const typed = try extract_declared_types_with_map(arena, source, type_nodes, &walk.aliases);
    var file_aliases: std.ArrayList(FileAlias) = .empty;
    var alias_it = walk.aliases.entries.iterator();
    while (alias_it.next()) |entry| {
        if (entry.value_ptr.name.len == 0) continue;
        const resolved = try walk.aliases.resolve(arena, entry.key_ptr.*);
        try file_aliases.append(arena, .{
            .name = entry.key_ptr.*,
            .raw = entry.value_ptr.name,
            .resolved = resolved.name,
            .resolved_path = resolved.path,
            .is_module = resolved.is_module,
        });
    }
    return .{
        .imports = walk.imports,
        .bindings = walk.bindings,
        .typed = typed,
        .aliases = file_aliases.items,
    };
}
/// Extracts declared-type bindings from highlight `@type` nodes using pre-extracted file aliases.
pub fn extract_declared_types(
    arena: Allocator,
    source: []const u8,
    type_nodes: []const ts.Node,
    file_aliases: []const FileAlias,
) Allocator.Error![]const TypedName {
    if (type_nodes.len == 0) return &.{};
    var aliases: FileAliasMap = .{};
    for (file_aliases) |fa| {
        try aliases.entries.put(arena, fa.name, .{
            .name = fa.resolved,
            .path = fa.resolved_path,
            .is_module = fa.is_module,
        });
    }
    return extract_declared_types_with_map(arena, source, type_nodes, &aliases);
}

fn extract_declared_types_with_map(
    arena: Allocator,
    source: []const u8,
    type_nodes: []const ts.Node,
    aliases: *const FileAliasMap,
) Allocator.Error![]const TypedName {
    if (type_nodes.len == 0) return &.{};
    var typed: std.ArrayList(TypedName) = .empty;
    var declared: std.hash_map.Auto(u32, void) = .empty;
    var type_starts: std.hash_map.Auto(u32, void) = .empty;
    var type_spans: std.hash_map.Auto(u64, void) = .empty;
    for (type_nodes) |node| {
        const start = ts.ts_node_start_byte(node);
        try type_starts.put(arena, start, {});
        try type_spans.put(arena, node_span_key(node), {});
    }
    for (type_nodes) |type_node| {
        const found = declaration_of_type(type_node, source, &type_spans) orelse continue;
        // The `Box` of `List<Box>` is an argument of a type, not the type of a name `List`.
        if (type_starts.contains(ts.ts_node_start_byte(found.name))) continue;
        // The first type of a declaration is the outer one: `List` of `x: List(Context)`.
        const slot = try declared.getOrPut(arena, ts.ts_node_start_byte(found.name));
        if (slot.found_existing) continue;
        const type_name = found.type_name;
        const target = try aliases.resolve(arena, type_name);
        const scope = enclosing_body_scope(found.decl);
        try typed.append(arena, .{
            .name = ts.text(found.name, source),
            .type_name = type_name,
            .resolved_type = target.name,
            .resolved_path = target.path,
            .line = ts.ts_node_start_point(found.name).row + 1,
            .start_byte = ts.ts_node_start_byte(found.name),
            .scope_end_line = scope.end_line,
            .scope_end_byte = scope.end_byte,
        });
    }
    return typed.items;
}

/// Adds the names that the import `node` binds.
fn bind_import(
    arena: Allocator,
    source: []const u8,
    node: ts.Node,
    row: ImportRow,
    index: u32,
    bindings: *std.ArrayList(Binding),
) Allocator.Error!void {
    if (row.kind == .zig_import and row.alias.len > 0) {
        return bindings.append(arena, .{
            .name = row.alias,
            .original = row.alias,
            .import = index,
        });
    }
    const before = bindings.items.len;
    switch (row.kind) {
        .zig_import => return,
        .require, .dynamic => {
            // `const { a } = require("x")`: the declaration whose value starts with the import.
            const start = ts.ts_node_start_byte(node);
            var cur = node;
            for (0..DECLARATION_DEPTH_MAX) |_| {
                const parent = ts.ts_node_parent(cur);
                if (ts.ts_node_is_null(parent)) break;
                const name = ts.ts_node_child_by_field_name(parent, "name", 4);
                if (!ts.ts_node_is_null(name) and ts.ts_node_end_byte(name) <= start) {
                    return bind_names(arena, source, name, "", index, bindings);
                }
                if (ts.ts_node_start_byte(parent) != start) break;
                cur = parent;
            }
            if (row.alias.len > 0) {
                return bindings.append(arena, .{
                    .name = row.alias,
                    .original = row.alias,
                    .import = index,
                });
            }
            return;
        },
        .import, .export_from, .use, .include, .using => {
            try bind_names(arena, source, node, row.target, index, bindings);
            if (bindings.items.len > before) return;
            // The target holds every name: `use kit::{a, b}`, `import kit.Context`.
            try bind_names(arena, source, node, "", index, bindings);
            if (bindings.items.len > before) return;
        },
    }
    if (row.kind == .include or row.kind == .export_from) {
        try bindings.append(arena, .{ .name = "", .original = "", .import = index });
        return;
    }
    const slash = if (std.mem.findScalarLast(u8, row.target, '/')) |at| at + 1 else 0;
    const last = row.target[slash..];
    try bindings.append(arena, .{ .name = last, .original = last, .import = index });
}

/// Adds the identifiers below `node` that are not in `target`, a slice of `source`.
fn bind_names(
    arena: Allocator,
    source: []const u8,
    node: ts.Node,
    target: []const u8,
    index: u32,
    bindings: *std.ArrayList(Binding),
) Allocator.Error!void {
    var cursor = ts.ts_tree_cursor_new(node);
    defer ts.ts_tree_cursor_delete(&cursor);
    walk: while (bindings.items.len < ROWS_PER_FILE_MAX) {
        const leaf = ts.ts_tree_cursor_current_node(&cursor);
        if (is_name_leaf(leaf)) {
            const name = ts.text(leaf, source);
            const in_target = @intFromPtr(name.ptr) >= @intFromPtr(target.ptr) and
                @intFromPtr(name.ptr) < @intFromPtr(target.ptr) + target.len;
            const original = original_name(leaf, source);
            if (!in_target) if (original) |from| {
                try bindings.append(arena, .{ .name = name, .original = from, .import = index });
            };
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
}

/// The name that `leaf` has in its module: `other` for the `o` of `other as o`. Null for
/// `other`, which the file does not bind.
fn original_name(leaf: ts.Node, source: []const u8) ?[]const u8 {
    const parent = ts.ts_node_parent(leaf);
    if (ts.ts_node_is_null(parent)) return ts.text(leaf, source);
    const pairs = [_][2][]const u8{
        .{ "alias", "name" },
        .{ "alias", "path" },
        .{ "value", "key" },
    };
    for (pairs) |pair| {
        const alias = ts.ts_node_child_by_field_name(parent, pair[0].ptr, @intCast(pair[0].len));
        const from = ts.ts_node_child_by_field_name(parent, pair[1].ptr, @intCast(pair[1].len));
        if (ts.ts_node_is_null(alias) or ts.ts_node_is_null(from)) continue;
        if (ts.ts_node_start_byte(alias) != ts.ts_node_start_byte(leaf)) return null;
        return split_callee_parts(ts.text(from, source)).leaf;
    }
    return ts.text(leaf, source);
}

fn is_name_leaf(node: ts.Node) bool {
    if (ts.ts_node_child_count(node) > 0 or !ts.ts_node_is_named(node)) return false;
    const kind = ts.kind(node);
    return is_identifier_kind(kind) or std.mem.find(u8, kind, "identifier") != null;
}
fn has_field(node: ts.Node, comptime name: []const u8) bool {
    return !ts.ts_node_is_null(ts.ts_node_child_by_field_name(node, name.ptr, name.len));
}

fn is_direct_type_wrapper(parent: ts.Node, cur: ts.Node) bool {
    if (ts.ts_node_end_byte(parent) != ts.ts_node_end_byte(cur)) return false;
    if (has_field(parent, "name") or
        has_field(parent, "pattern") or
        has_field(parent, "declarator") or
        has_field(parent, "parameters") or
        has_field(parent, "element") or
        has_field(parent, "value") or
        has_field(parent, "operand"))
    {
        return false;
    }
    if (ts.ts_node_named_child_count(parent) == 1) return true;
    const type_field = ts.ts_node_child_by_field_name(parent, "type", 4);
    return !ts.ts_node_is_null(type_field) and ts.ts_node_eq(type_field, cur);
}

fn node_span_key(node: ts.Node) u64 {
    return (@as(u64, ts.ts_node_start_byte(node)) << 32) | ts.ts_node_end_byte(node);
}

fn qualified_type_start(
    parent: ts.Node,
    rhs: ts.Node,
    type_spans: *const std.hash_map.Auto(u64, void),
) ?u32 {
    if (ts.ts_node_end_byte(parent) != ts.ts_node_end_byte(rhs)) return null;
    if (ts.ts_node_named_child_count(parent) != 2 or ts.ts_node_child_count(parent) != 3) {
        return null;
    }
    if (!ts.ts_node_eq(ts.ts_node_named_child(parent, 1), rhs)) return null;
    if (has_field(parent, "type") or
        has_field(parent, "key") or
        has_field(parent, "element") or
        has_field(parent, "parameters"))
    {
        return null;
    }
    const lhs = ts.ts_node_named_child(parent, 0);
    if (type_spans.contains(node_span_key(lhs))) return null;
    return dotted_name_start(lhs, type_spans, 0);
}

fn dotted_name_start(
    node: ts.Node,
    type_spans: *const std.hash_map.Auto(u64, void),
    depth: u32,
) ?u32 {
    if (depth >= DECLARATION_DEPTH_MAX) return null;
    if (is_name_leaf(node)) return ts.ts_node_start_byte(node);
    if (ts.ts_node_named_child_count(node) == 1) {
        const inner = ts.ts_node_named_child(node, 0);
        if (ts.ts_node_end_byte(inner) == ts.ts_node_end_byte(node)) {
            return dotted_name_start(inner, type_spans, depth + 1);
        }
        return null;
    }
    if (ts.ts_node_named_child_count(node) != 2 or ts.ts_node_child_count(node) != 3) return null;
    const lhs = ts.ts_node_named_child(node, 0);
    const rhs = ts.ts_node_named_child(node, 1);
    if (!is_name_leaf(rhs) or type_spans.contains(node_span_key(lhs))) return null;
    return dotted_name_start(lhs, type_spans, depth + 1);
}

fn is_in_signature_list(node: ts.Node) bool {
    const list = ts.ts_node_parent(node);
    if (ts.ts_node_is_null(list)) return false;
    const owner = ts.ts_node_parent(list);
    if (ts.ts_node_is_null(owner)) return false;
    const params = ts.ts_node_child_by_field_name(owner, "parameters", 10);
    if (!ts.ts_node_is_null(params) and ts.ts_node_eq(params, list)) return true;
    const body = ts.ts_node_child_by_field_name(owner, "body", 4);
    return !ts.ts_node_is_null(body) and !ts.ts_node_eq(body, list);
}

fn declaration_name_node(parent: ts.Node, type_child: ts.Node) ?ts.Node {
    const fields = [_][]const u8{ "name", "pattern", "declarator", "left" };
    for (fields) |field| {
        const child = ts.ts_node_child_by_field_name(parent, field.ptr, @intCast(field.len));
        if (!ts.ts_node_is_null(child) and !ts.ts_node_eq(child, type_child)) return child;
    }
    if (is_in_signature_list(parent) and
        !has_field(parent, "value") and
        !has_field(parent, "operand") and
        ts.ts_node_named_child_count(parent) == 2)
    {
        const first = ts.ts_node_named_child(parent, 0);
        const second = ts.ts_node_named_child(parent, 1);
        const other = if (ts.ts_node_eq(first, type_child)) second else first;
        if (is_name_leaf(other)) return other;
    }
    return null;
}

fn enclosing_body_scope(node: ts.Node) struct { end_line: u32, end_byte: u32 } {
    var cur = ts.ts_node_parent(node);
    while (!ts.ts_node_is_null(cur)) : (cur = ts.ts_node_parent(cur)) {
        const is_fn_like = has_field(cur, "parameters") or
            has_field(cur, "parameter") or
            has_field(cur, "declarator");
        if (has_field(cur, "body") and is_fn_like) {
            return .{
                .end_line = ts.ts_node_end_point(cur).row + 1,
                .end_byte = ts.ts_node_end_byte(cur),
            };
        }
    }
    return .{ .end_line = 0, .end_byte = 0 };
}

/// The name and declaration node that share a typed declaration with `type_node`, and the type
/// name as written. Proved purely from `@type` captures and tree-sitter structure/fields.
fn declaration_of_type(
    type_node: ts.Node,
    source: []const u8,
    type_spans: *const std.hash_map.Auto(u64, void),
) ?struct { name: ts.Node, decl: ts.Node, type_name: []const u8 } {
    var type_start = ts.ts_node_start_byte(type_node);
    const type_end = ts.ts_node_end_byte(type_node);
    var cur = type_node;
    for (0..DECLARATION_DEPTH_MAX) |_| {
        const parent = ts.ts_node_parent(cur);
        if (ts.ts_node_is_null(parent)) return null;
        if (qualified_type_start(parent, cur, type_spans)) |start| {
            type_start = start;
            cur = parent;
            continue;
        }
        if (!has_field(parent, "parameters")) {
            const type_field = ts.ts_node_child_by_field_name(parent, "type", 4);
            if (!ts.ts_node_is_null(type_field) and ts.ts_node_eq(type_field, cur)) {
                if (declaration_name_node(parent, cur)) |name_node| {
                    if (declared_leaf(name_node)) |name| {
                        return .{
                            .name = name,
                            .decl = parent,
                            .type_name = source[type_start..type_end],
                        };
                    }
                }
            }
        }
        if (is_direct_type_wrapper(parent, cur)) {
            cur = parent;
            continue;
        }
        return null;
    }
    return null;
}

/// The name of a declarator: `ctx` of the `*ctx` in `Context *ctx`.
fn declared_leaf(node: ts.Node) ?ts.Node {
    var cur = node;
    for (0..DECLARATION_DEPTH_MAX) |_| {
        if (is_name_leaf(cur)) return cur;
        if (has_field(cur, "parameters")) return null;
        const declarator = ts.ts_node_child_by_field_name(cur, "declarator", 10);
        const next = if (ts.ts_node_is_null(declarator))
            ts.ts_node_child_by_field_name(cur, "name", 4)
        else
            declarator;
        if (ts.ts_node_is_null(next)) return null;
        cur = next;
    }
    return null;
}

/// Extracts normalized identifier reference rows across built-in code grammars.
pub fn extract_refs(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const RefRow {
    return extract_refs_filtered(arena, path, source, tree, defs, .{});
}

pub const RefsExtract = struct {
    rows: []const RefRow,
    truncated: bool,
};

/// Extracts normalized identifier reference rows, pushing `filter` into the AST walk.
pub fn extract_refs_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
) Allocator.Error![]const RefRow {
    return (try extract_refs_filtered_status(arena, path, source, tree, defs, filter)).rows;
}

/// Extracts normalized identifier reference rows and reports whether a per-file cap stopped the walk.
pub fn extract_refs_filtered_status(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
) Allocator.Error!RefsExtract {
    return extract_refs_filtered_status_with_config(arena, path, source, tree, defs, filter, null);
}

/// Extracts normalized identifier reference rows using a preloaded `ImportConfig` and reports
/// whether a per-file cap stopped the walk.
pub fn extract_refs_filtered_status_with_config(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
    config: ?*const import_config.ImportConfig,
) Allocator.Error!RefsExtract {
    var rows: std.ArrayList(RefRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var enc: EnclosingCursor = .init(defs);
    const blocks = try test_blocks_of(arena, path, source, tree);
    const lang_rule: ?import_config.LangRule = if (language_for_path(path).builtin) |b|
        if (config) |cfg|
            cfg.get(@tagName(b))
        else
            import_config.ImportConfig.default_rule(@tagName(b))
    else
        null;
    const rule_ptr: ?*const import_config.LangRule = if (lang_rule) |*r| r else null;

    const nodes_limit = if (filter.active()) NODES_FILTERED_MAX else NODES_MAX;
    var visited: u32 = 0;
    walk: while (visited < nodes_limit and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        var descend = true;
        if (std.mem.find(u8, k, "comment") != null) {
            descend = false;
        } else if (is_string_node(k)) {
            descend = string_has_interpolation(node);
        } else if (ts.ts_node_child_count(node) == 0 and ts.ts_node_is_named(node)) {
            descend = false;
            if (is_identifier_node(node, k, rule_ptr)) {
                const name = ts.text(node, source);
                if (name.len > 0 and filter.matches(name)) {
                    const start_line = ts.ts_node_start_point(node).row + 1;
                    const kind: RefKind = classify_ref(node, defs, start_line, name, rule_ptr);
                    const member = ref_member_info(node, source, rule_ptr);
                    const enc_info = enc.lookup_info(start_line);
                    try rows.append(arena, .{
                        .path = path,
                        .line = start_line,
                        .name = name,
                        .enclosing = enc_info.name,
                        .enclosing_type = enc_info.enclosing_type,
                        .kind = kind,
                        .text = line_text_at_byte(source, ts.ts_node_start_byte(node)),
                        .test_block = blocks.at(start_line),
                        .start_byte = ts.ts_node_start_byte(node),
                        .is_member = member.is_member,
                        .qualifier = member.qualifier,
                    });
                }
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    const truncated = visited >= nodes_limit or rows.items.len >= ROWS_PER_FILE_MAX;
    return .{ .rows = rows.items, .truncated = truncated };
}

/// Extracts Markdown headings, fenced code blocks, and links in one pass.
pub const MarkdownData = struct {
    headings: []const HeadingRow = &.{},
    code_blocks: []const CodeBlockRow = &.{},
    links: []const LinkRow = &.{},
};

pub fn extract_markdown(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error!MarkdownData {
    var headings: std.ArrayList(HeadingRow) = .empty;
    var code_blocks: std.ArrayList(CodeBlockRow) = .empty;
    var links: std.ArrayList(LinkRow) = .empty;

    // Heading stack by level (1..6) to compute `parent` and enclosing `heading`.
    var stack: [7][]const u8 = @splat("");
    var current_heading: []const u8 = "";

    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;
    var fence_start_line: u32 = 0;
    var fence_lang: []const u8 = "";
    var fence_heading: []const u8 = "";
    var fence_body_start: usize = 0;

    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const raw_line = source[pos..nl];
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;

        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (in_fence) {
            if (is_closing_fence(trimmed, fence_char, fence_len)) {
                const body_end = if (pos > 0 and pos >= fence_body_start)
                    std.mem.trimEnd(u8, source[fence_body_start..pos], "\r\n")
                else
                    "";
                if (code_blocks.items.len < ROWS_PER_FILE_MAX) {
                    try code_blocks.append(arena, .{
                        .path = path,
                        .line = fence_start_line,
                        .end_line = line_num,
                        .lang = fence_lang,
                        .text = body_end,
                        .heading = fence_heading,
                    });
                }
                in_fence = false;
            }
            pos = next_pos;
            continue;
        }

        // Opening fenced code block (``` or ~~~)
        if (parse_opening_fence(trimmed)) |fence| {
            in_fence = true;
            fence_char = fence.char;
            fence_len = fence.len;
            fence_start_line = line_num;
            fence_lang = fence.lang;
            fence_heading = current_heading;
            fence_body_start = if (nl < source.len) nl + 1 else source.len;
            pos = next_pos;
            continue;
        }

        // ATX heading (# .. ######)
        if (parse_atx_heading(trimmed)) |h| {
            var parent: []const u8 = "";
            var lvl = h.level - 1;
            while (lvl >= 1) : (lvl -= 1) {
                if (stack[lvl].len > 0) {
                    parent = stack[lvl];
                    break;
                }
            }
            stack[h.level] = h.text;
            for (h.level + 1..7) |clear_lvl| stack[clear_lvl] = "";
            current_heading = h.text;
            if (headings.items.len < ROWS_PER_FILE_MAX) {
                try headings.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .level = h.level,
                    .text = h.text,
                    .parent = parent,
                });
            }
            try extract_inline_links(arena, &links, path, line_num, h.text, current_heading);
            pos = next_pos;
            continue;
        }

        // Inline links [text](target) and autolinks <https://...>
        try extract_inline_links(arena, &links, path, line_num, line, current_heading);
        pos = next_pos;
    }

    // Unclosed fence at EOF
    if (in_fence and code_blocks.items.len < ROWS_PER_FILE_MAX) {
        const body = if (fence_body_start <= source.len)
            std.mem.trimEnd(u8, source[fence_body_start..], "\r\n")
        else
            "";
        try code_blocks.append(arena, .{
            .path = path,
            .line = fence_start_line,
            .end_line = line_num,
            .lang = fence_lang,
            .text = body,
            .heading = fence_heading,
        });
    }

    return .{
        .headings = headings.items,
        .code_blocks = code_blocks.items,
        .links = links.items,
    };
}

/// Extracts normalized key-value `PairRow` entries across YAML, JSON, TOML, and Zig ZON.
pub fn extract_pairs(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: ?*const ts.Tree,
    lang: LangInfo,
) Allocator.Error![]const PairRow {
    var rows: std.ArrayList(PairRow) = .empty;
    if (lang.is_zon) {
        var parser: ZonParser = .{ .source = source, .path = path };
        try parser.parse_root(arena, &rows);
        return rows.items;
    }
    const builtin = lang.builtin orelse return &.{};
    const t = tree orelse return &.{};
    switch (builtin) {
        .json => try extract_json_pairs(
            arena,
            &rows,
            path,
            source,
            ts.ts_tree_root_node(t),
            "",
            0,
        ),
        .yaml => try extract_yaml_pairs(
            arena,
            &rows,
            path,
            source,
            ts.ts_tree_root_node(t),
            "",
            0,
        ),
        .toml => try extract_toml_pairs(arena, &rows, path, source, ts.ts_tree_root_node(t)),
        else => {},
    }
    return rows.items;
}

// ---------------------------------------------------------------------------
// Pair extractors: JSON, YAML, TOML, Zig ZON
// ---------------------------------------------------------------------------

fn join_key_path(arena: Allocator, prefix: []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return key;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, key });
}

const JSON_NODES = std.StaticStringMap(enum { pair }).initComptime(.{
    .{ "pair", .pair },
});

const JSON_VALUE_KINDS = std.StaticStringMap(PairKind).initComptime(.{
    .{ "string", .string },
    .{ "number", .number },
    .{ "true", .boolean },
    .{ "false", .boolean },
    .{ "null", .null },
    .{ "object", .object },
    .{ "array", .array },
});

fn extract_json_pairs(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    prefix: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth >= RECURSION_MAX or rows.items.len >= ROWS_PER_FILE_MAX) return;
    if (JSON_NODES.has(ts.kind(node))) {
        const key_node = ts.ts_node_child_by_field_name(node, "key", 3);
        const val_node = ts.ts_node_child_by_field_name(node, "value", 5);
        if (!ts.ts_node_is_null(key_node) and !ts.ts_node_is_null(val_node)) {
            const key = try unquote_string(arena, ts.text(key_node, source));
            const key_path = try join_key_path(arena, prefix, key);
            const val_kind = JSON_VALUE_KINDS.get(ts.kind(val_node)) orelse .string;
            const val_text = if (val_kind == .string)
                try unquote_string(arena, ts.text(val_node, source))
            else
                std.mem.trim(u8, ts.text(val_node, source), " \t\r\n");
            try rows.append(arena, .{
                .path = path,
                .line = ts.ts_node_start_point(node).row + 1,
                .key = key,
                .key_path = key_path,
                .value = val_text,
                .kind = val_kind,
            });
            if (val_kind == .object or val_kind == .array) {
                try extract_json_pairs(arena, rows, path, source, val_node, key_path, depth + 1);
            }
            return;
        }
    }
    const count = ts.ts_node_named_child_count(node);
    for (0..count) |i| {
        const child = ts.ts_node_named_child(node, @intCast(i));
        try extract_json_pairs(arena, rows, path, source, child, prefix, depth + 1);
    }
}

const YamlNode = enum {
    pair,
    wrapper,
    object,
    array,
    quoted,
    plain,
};

const YAML_NODES = std.StaticStringMap(YamlNode).initComptime(.{
    .{ "block_mapping_pair", .pair },
    .{ "flow_pair", .pair },
    .{ "block_node", .wrapper },
    .{ "flow_node", .wrapper },
    .{ "block_mapping", .object },
    .{ "flow_mapping", .object },
    .{ "block_sequence", .array },
    .{ "flow_sequence", .array },
    .{ "double_quote_scalar", .quoted },
    .{ "single_quote_scalar", .quoted },
    .{ "block_scalar", .quoted },
    .{ "plain_scalar", .plain },
});

fn extract_yaml_pairs(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    prefix: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth >= RECURSION_MAX or rows.items.len >= ROWS_PER_FILE_MAX) return;
    if (YAML_NODES.get(ts.kind(node)) == .pair) {
        const key_node = ts.ts_node_child_by_field_name(node, "key", 3);
        const val_node = ts.ts_node_child_by_field_name(node, "value", 5);
        if (!ts.ts_node_is_null(key_node)) {
            const raw_key = std.mem.trim(u8, ts.text(key_node, source), " \t\r\n");
            const key = try unquote_string(arena, raw_key);
            const key_path = try join_key_path(arena, prefix, key);
            if (!ts.ts_node_is_null(val_node)) {
                const unwrapped = unwrap_yaml_value(val_node);
                const val_kind = classify_yaml_value(
                    ts.kind(unwrapped),
                    ts.text(unwrapped, source),
                );
                const raw_val = std.mem.trim(u8, ts.text(unwrapped, source), " \t\r\n");
                const val_text = if (val_kind == .string)
                    try unquote_string(arena, raw_val)
                else
                    raw_val;
                try rows.append(arena, .{
                    .path = path,
                    .line = ts.ts_node_start_point(node).row + 1,
                    .key = key,
                    .key_path = key_path,
                    .value = val_text,
                    .kind = val_kind,
                });
                if (val_kind == .object or val_kind == .array) {
                    try extract_yaml_pairs(
                        arena,
                        rows,
                        path,
                        source,
                        val_node,
                        key_path,
                        depth + 1,
                    );
                }
            } else {
                try rows.append(arena, .{
                    .path = path,
                    .line = ts.ts_node_start_point(node).row + 1,
                    .key = key,
                    .key_path = key_path,
                    .value = "",
                    .kind = .null,
                });
            }
            return;
        }
    }
    const count = ts.ts_node_named_child_count(node);
    for (0..count) |i| {
        const child = ts.ts_node_named_child(node, @intCast(i));
        try extract_yaml_pairs(arena, rows, path, source, child, prefix, depth + 1);
    }
}

fn unwrap_yaml_value(node: ts.Node) ts.Node {
    var cur = node;
    var depth: u32 = 0;
    while (depth < 6) : (depth += 1) {
        if (YAML_NODES.get(ts.kind(cur)) == .wrapper) {
            if (ts.ts_node_named_child_count(cur) > 0) {
                cur = ts.ts_node_named_child(cur, 0);
                continue;
            }
        }
        break;
    }
    return cur;
}

fn classify_yaml_value(kind: []const u8, text: []const u8) PairKind {
    if (YAML_NODES.get(kind)) |yn| switch (yn) {
        .object => return .object,
        .array => return .array,
        .quoted => return .string,
        .plain, .pair, .wrapper => {},
    };
    return classify_scalar_text(std.mem.trim(u8, text, " \t\r\n"));
}

const TomlNode = enum { table, key, pair, inline_table };

const TOML_NODES = std.StaticStringMap(TomlNode).initComptime(.{
    .{ "table", .table },
    .{ "table_array_element", .table },
    .{ "bare_key", .key },
    .{ "quoted_key", .key },
    .{ "dotted_key", .key },
    .{ "pair", .pair },
    .{ "inline_table", .inline_table },
});

const TOML_VALUE_KINDS = std.StaticStringMap(PairKind).initComptime(.{
    .{ "string", .string },
    .{ "integer", .number },
    .{ "float", .number },
    .{ "boolean", .boolean },
    .{ "inline_table", .object },
    .{ "array", .array },
});

fn extract_toml_pairs(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    root: ts.Node,
) Allocator.Error!void {
    const count = ts.ts_node_named_child_count(root);
    for (0..count) |i| {
        if (rows.items.len >= ROWS_PER_FILE_MAX) return;
        const child = ts.ts_node_named_child(root, @intCast(i));
        switch (TOML_NODES.get(ts.kind(child)) orelse continue) {
            .table => {
                var table_prefix: []const u8 = "";
                const sub_count = ts.ts_node_named_child_count(child);
                for (0..sub_count) |j| {
                    const sub = ts.ts_node_named_child(child, @intCast(j));
                    switch (TOML_NODES.get(ts.kind(sub)) orelse continue) {
                        .key => {
                            table_prefix = std.mem.trim(u8, ts.text(sub, source), " \t\r\n");
                        },
                        .pair => try emit_toml_pair(
                            arena,
                            rows,
                            path,
                            source,
                            sub,
                            table_prefix,
                            0,
                        ),
                        else => {},
                    }
                }
            },
            .pair => try emit_toml_pair(arena, rows, path, source, child, "", 0),
            else => {},
        }
    }
}

fn emit_toml_pair(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    prefix: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth >= RECURSION_MAX or rows.items.len >= ROWS_PER_FILE_MAX) return;
    if (ts.ts_node_named_child_count(node) < 2) return;
    const key_node = ts.ts_node_named_child(node, 0);
    const val_node = ts.ts_node_named_child(node, 1);
    const raw_key = std.mem.trim(u8, ts.text(key_node, source), " \t\r\n");
    const key = try unquote_string(arena, raw_key);
    const key_path = try join_key_path(arena, prefix, key);
    const vk = ts.kind(val_node);
    const val_kind = TOML_VALUE_KINDS.get(vk) orelse .string;
    const raw_val = std.mem.trim(u8, ts.text(val_node, source), " \t\r\n");
    const val_text = if (val_kind == .string) try unquote_string(arena, raw_val) else raw_val;
    try rows.append(arena, .{
        .path = path,
        .line = ts.ts_node_start_point(node).row + 1,
        .key = key,
        .key_path = key_path,
        .value = val_text,
        .kind = val_kind,
    });
    if (TOML_NODES.get(vk) == .inline_table) {
        const sub_count = ts.ts_node_named_child_count(val_node);
        for (0..sub_count) |i| {
            const sub = ts.ts_node_named_child(val_node, @intCast(i));
            if (TOML_NODES.get(ts.kind(sub)) == .pair) {
                try emit_toml_pair(arena, rows, path, source, sub, key_path, depth + 1);
            }
        }
    }
}

const ZonParser = struct {
    source: []const u8,
    path: []const u8,
    pos: usize = 0,
    line: u32 = 1,

    fn skip_ws(self: *ZonParser) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '\n') {
                self.line += 1;
                self.pos += 1;
            } else if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.source.len and
                self.source[self.pos + 1] == '/')
            {
                while (self.pos < self.source.len and self.source[self.pos] != '\n') self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn parse_root(
        self: *ZonParser,
        arena: Allocator,
        rows: *std.ArrayList(PairRow),
    ) Allocator.Error!void {
        self.skip_ws();
        if (self.pos + 1 < self.source.len and
            self.source[self.pos] == '.' and self.source[self.pos + 1] == '{')
        {
            self.pos += 2;
            try self.parse_struct_body(arena, rows, "", 0);
        }
    }

    fn parse_struct_body(
        self: *ZonParser,
        arena: Allocator,
        rows: *std.ArrayList(PairRow),
        prefix: []const u8,
        depth: u32,
    ) Allocator.Error!void {
        if (depth > 32) return;
        while (self.pos < self.source.len and rows.items.len < ROWS_PER_FILE_MAX) {
            self.skip_ws();
            if (self.pos >= self.source.len) return;
            if (self.source[self.pos] == '}') {
                self.pos += 1;
                return;
            }
            if (self.source[self.pos] == ',') {
                self.pos += 1;
                continue;
            }
            if (self.source[self.pos] == '.') {
                const saved_pos = self.pos;
                const saved_line = self.line;
                self.pos += 1;
                self.skip_ws();
                const key = try self.parse_key(arena);
                self.skip_ws();
                if (self.pos < self.source.len and self.source[self.pos] == '=') {
                    self.pos += 1;
                    self.skip_ws();
                    const key_path = try join_key_path(arena, prefix, key);
                    const val = try self.parse_value(arena, rows, key_path, depth + 1);
                    try rows.append(arena, .{
                        .path = self.path,
                        .line = saved_line,
                        .key = key,
                        .key_path = key_path,
                        .value = val.text,
                        .kind = val.kind,
                    });
                    continue;
                }
                self.pos = saved_pos;
                self.line = saved_line;
            }
            // Positional element (tuple/array item) — skip value
            _ = try self.parse_value(arena, rows, prefix, depth + 1);
        }
    }

    fn parse_key(self: *ZonParser, arena: Allocator) Allocator.Error![]const u8 {
        if (self.pos + 1 < self.source.len and
            self.source[self.pos] == '@' and self.source[self.pos + 1] == '"')
        {
            self.pos += 1;
            const raw = self.scan_quoted();
            return unquote_string(arena, raw);
        }
        const start = self.pos;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.pos += 1;
            } else {
                break;
            }
        }
        return self.source[start..self.pos];
    }

    const ParsedVal = struct { text: []const u8, kind: PairKind };

    fn parse_value(
        self: *ZonParser,
        arena: Allocator,
        rows: *std.ArrayList(PairRow),
        key_path: []const u8,
        depth: u32,
    ) Allocator.Error!ParsedVal {
        self.skip_ws();
        if (self.pos >= self.source.len) return .{ .text = "", .kind = .null };
        // Nested struct/array `.{ ... }`
        if (self.pos + 1 < self.source.len and
            self.source[self.pos] == '.' and self.source[self.pos + 1] == '{')
        {
            const start = self.pos;
            self.pos += 2;
            const before = rows.items.len;
            try self.parse_struct_body(arena, rows, key_path, depth);
            const raw = self.source[start..self.pos];
            const kind: PairKind = if (rows.items.len > before) .object else .array;
            return .{ .text = raw, .kind = kind };
        }
        // Quoted string
        if (self.source[self.pos] == '"') {
            const raw = self.scan_quoted();
            return .{ .text = try unquote_string(arena, raw), .kind = .string };
        }
        // Scalar token (number, bool, null, enum literal `.foo`)
        const start = self.pos;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ',' or c == '}' or c == '\n' or c == '\r') break;
            if (c == '/' and self.pos + 1 < self.source.len and
                self.source[self.pos + 1] == '/') break;
            self.pos += 1;
        }
        const raw = std.mem.trim(u8, self.source[start..self.pos], " \t");
        return .{ .text = raw, .kind = classify_scalar_text(raw) };
    }

    fn scan_quoted(self: *ZonParser) []const u8 {
        const start = self.pos;
        if (self.pos >= self.source.len or self.source[self.pos] != '"') return "";
        self.pos += 1;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '\\' and self.pos + 1 < self.source.len) {
                self.pos += 2;
                continue;
            }
            if (c == '\n') self.line += 1;
            self.pos += 1;
            if (c == '"') break;
        }
        return self.source[start..self.pos];
    }
};

const SCALAR_LITERALS = std.StaticStringMap(PairKind).initComptime(.{
    .{ "null", .null },
    .{ "~", .null },
    .{ "true", .boolean },
    .{ "false", .boolean },
});

fn classify_scalar_text(text: []const u8) PairKind {
    if (text.len == 0) return .null;
    if (SCALAR_LITERALS.get(text)) |k| return k;
    if (is_number_text(text)) return .number;
    return .string;
}

fn is_number_text(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-' or s[0] == '+') i = 1;
    if (i >= s.len) return false;
    var has_digit = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isDigit(c)) {
            has_digit = true;
        } else if (c == '.' or c == '_' or c == 'e' or c == 'E' or
            c == '+' or c == '-' or c == 'x' or c == 'X')
        {
            continue;
        } else {
            return false;
        }
    }
    return has_digit;
}

// ---------------------------------------------------------------------------
// Markdown helpers
// ---------------------------------------------------------------------------

const FenceOpen = struct { char: u8, len: usize, lang: []const u8 };

fn parse_opening_fence(trimmed: []const u8) ?FenceOpen {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) n += 1;
    if (n < 3) return null;
    const rest = std.mem.trim(u8, trimmed[n..], " \t");
    // Backtick fence info string cannot contain backticks.
    if (ch == '`' and std.mem.findScalar(u8, rest, '`') != null) return null;
    // Language is the first whitespace-delimited token of the info string.
    const lang_end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
    return .{ .char = ch, .len = n, .lang = rest[0..lang_end] };
}

fn is_closing_fence(trimmed: []const u8, char: u8, min_len: usize) bool {
    if (trimmed.len < min_len or trimmed[0] != char) return false;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == char) n += 1;
    if (n < min_len) return false;
    return std.mem.trim(u8, trimmed[n..], " \t").len == 0;
}

const AtxHeading = struct { level: u32, text: []const u8 };

fn parse_atx_heading(trimmed: []const u8) ?AtxHeading {
    if (trimmed.len == 0 or trimmed[0] != '#') return null;
    var lvl: u32 = 0;
    while (lvl < trimmed.len and lvl < 7 and trimmed[lvl] == '#') lvl += 1;
    if (lvl == 0 or lvl > 6) return null;
    if (lvl < trimmed.len and trimmed[lvl] != ' ' and trimmed[lvl] != '\t') return null;
    var text = std.mem.trim(u8, trimmed[lvl..], " \t");
    text = std.mem.trimEnd(u8, text, "#");
    text = std.mem.trimEnd(u8, text, " \t");
    return .{ .level = lvl, .text = text };
}

fn extract_inline_links(
    arena: Allocator,
    links: *std.ArrayList(LinkRow),
    path: []const u8,
    line_num: u32,
    line: []const u8,
    heading: []const u8,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < line.len and links.items.len < ROWS_PER_FILE_MAX) {
        if (line[i] == '[') {
            if (std.mem.findScalarPos(u8, line, i + 1, ']')) |close_b| {
                if (close_b + 1 < line.len and line[close_b + 1] == '(') {
                    if (std.mem.findScalarPos(u8, line, close_b + 2, ')')) |close_p| {
                        const label = line[i + 1 .. close_b];
                        const raw_target = std.mem.trim(u8, line[close_b + 2 .. close_p], " \t");
                        const target_end = std.mem.findAny(
                            u8,
                            raw_target,
                            " \t",
                        ) orelse raw_target.len;
                        const target = raw_target[0..target_end];
                        if (target.len > 0 and links.items.len < ROWS_PER_FILE_MAX) {
                            try links.append(arena, .{
                                .path = path,
                                .line = line_num,
                                .text = label,
                                .target = target,
                                .heading = heading,
                            });
                        }
                        i = close_p + 1;
                        continue;
                    }
                }
            }
        } else if (line[i] == '<') {
            if (std.mem.findScalarPos(u8, line, i + 1, '>')) |close_a| {
                const inside = line[i + 1 .. close_a];
                if (std.mem.startsWith(u8, inside, "http://") or
                    std.mem.startsWith(u8, inside, "https://"))
                {
                    if (links.items.len < ROWS_PER_FILE_MAX) {
                        try links.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .text = inside,
                            .target = inside,
                            .heading = heading,
                        });
                    }
                    i = close_a + 1;
                    continue;
                }
            }
        }
        i += 1;
    }
}

// ---------------------------------------------------------------------------
// Code AST classification helpers
// ---------------------------------------------------------------------------

const CallNodeKind = enum { call, new_expr };

const CALL_NODE_KINDS = std.StaticStringMap(CallNodeKind).initComptime(.{
    .{ "call_expression", .call },
    .{ "call", .call },
    .{ "function_call", .call },
    .{ "method_invocation", .call },
    .{ "invocation_expression", .call },
    .{ "function_call_expression", .call },
    .{ "member_call_expression", .call },
    .{ "scoped_call_expression", .call },
    .{ "macro_invocation", .call },
    .{ "command", .call },
    .{ "new_expression", .new_expr },
});

fn is_call_node(kind: []const u8) bool {
    return CALL_NODE_KINDS.has(kind);
}

const CALLEE_WRAPPER_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "pointer_type", {} },
    .{ "nullable_type", {} },
    .{ "optional_type", {} },
    .{ "parenthesized_expression", {} },
    .{ "pointer_expression", {} },
});

const MEMBER_EXPR_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "field_expression", {} },
    .{ "member_expression", {} },
    .{ "attribute", {} },
    .{ "selector_expression", {} },
    .{ "scoped_identifier", {} },
    .{ "qualified_identifier", {} },
    .{ "field_access", {} },
    .{ "navigation_expression", {} },
    .{ "method_expression", {} },
});
const REF_MEMBER_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "field_expression", {} },
    .{ "member_expression", {} },
    .{ "attribute", {} },
    .{ "selector_expression", {} },
    .{ "scoped_identifier", {} },
    .{ "scoped_type_identifier", {} },
    .{ "qualified_identifier", {} },
    .{ "qualified_type", {} },
    .{ "qualified_name", {} },
    .{ "nested_type_identifier", {} },
    .{ "nested_identifier", {} },
    .{ "field_access", {} },
    .{ "member_access_expression", {} },
    .{ "nullsafe_member_access_expression", {} },
    .{ "scoped_property_access_expression", {} },
    .{ "class_constant_access_expression", {} },
    .{ "dot_index_expression", {} },
    .{ "method_index_expression", {} },
    .{ "navigation_expression", {} },
    .{ "method_expression", {} },
    .{ "scope_resolution", {} },
});

const UNARY_MEMBER_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "enum_literal", {} },
    .{ "implicit_selector_expression", {} },
});

const MEMBER_SUFFIX_WRAPPER_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "member_binding_expression", {} },
    .{ "navigation_suffix", {} },
});

const REF_QUALIFIER_DEPTH_MAX: u8 = 8;
const REF_QUALIFIER_BYTES_MAX: usize = 256;

const RefMemberInfo = struct {
    is_member: bool = false,
    qualifier: []const u8 = "",
};

const MemberParts = struct {
    lhs: ts.Node,
    rhs: ts.Node,
};

fn is_comment_node(node: ts.Node) bool {
    return std.mem.find(u8, ts.kind(node), "comment") != null;
}

fn has_comment_child(node: ts.Node) bool {
    const count = ts.ts_node_named_child_count(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        if (is_comment_node(ts.ts_node_named_child(node, i))) return true;
    }
    return false;
}

fn member_node_parts(parent: ts.Node) ?MemberParts {
    const rhs_fields = [_][]const u8{
        "member", "field", "property", "attribute", "name", "method",
    };
    const lhs_fields = [_][]const u8{
        "object", "value",   "argument",   "operand",   "path",  "scope",
        "module", "package", "expression", "qualifier", "table", "receiver",
    };
    var rhs: ?ts.Node = null;
    for (rhs_fields) |f| {
        const ch = ts.ts_node_child_by_field_name(parent, f.ptr, @intCast(f.len));
        if (!ts.ts_node_is_null(ch)) {
            rhs = ch;
            break;
        }
    }
    var lhs: ?ts.Node = null;
    for (lhs_fields) |f| {
        const ch = ts.ts_node_child_by_field_name(parent, f.ptr, @intCast(f.len));
        if (!ts.ts_node_is_null(ch)) {
            lhs = ch;
            break;
        }
    }
    if (lhs == null or rhs == null) {
        const count = ts.ts_node_named_child_count(parent);
        var first: ?ts.Node = null;
        var last: ?ts.Node = null;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const ch = ts.ts_node_named_child(parent, i);
            if (is_comment_node(ch)) continue;
            if (first == null) first = ch;
            last = ch;
        }
        if (lhs == null) lhs = first;
        if (rhs == null) rhs = last;
    }
    const l = lhs orelse return null;
    const r = rhs orelse return null;
    if (ts.ts_node_eq(l, r)) return null;
    return .{ .lhs = l, .rhs = r };
}

fn is_pure_qualifier_node(
    node: ts.Node,
    rule: ?*const import_config.LangRule,
    depth: u8,
) bool {
    if (depth >= REF_QUALIFIER_DEPTH_MAX) return false;
    const k = ts.kind(node);
    if (is_identifier_node(node, k, rule)) return true;
    if (!REF_MEMBER_KINDS.has(k)) return false;
    if (has_comment_child(node)) return false;
    const parts = member_node_parts(node) orelse return false;
    const rk = ts.kind(parts.rhs);
    if (!is_identifier_node(parts.rhs, rk, rule)) return false;
    return is_pure_qualifier_node(parts.lhs, rule, depth + 1);
}

fn qualifier_text_of(
    lhs: ts.Node,
    source: []const u8,
    rule: ?*const import_config.LangRule,
) []const u8 {
    const target = unwrap_callee_target(lhs);
    if (!is_pure_qualifier_node(target, rule, 0)) return "";
    const text = ts.text(target, source);
    if (text.len == 0 or text.len > REF_QUALIFIER_BYTES_MAX) return "";
    if (std.mem.findAny(u8, text, " \t\r\n") != null) return "";
    return text;
}

/// Extracts AST-based member qualifier info for an identifier ref without scanning raw text.
fn ref_member_info(
    node: ts.Node,
    source: []const u8,
    rule: ?*const import_config.LangRule,
) RefMemberInfo {
    const parent = ts.ts_node_parent(node);
    if (ts.ts_node_is_null(parent)) return .{};
    const pk = ts.kind(parent);

    if (UNARY_MEMBER_KINDS.has(pk)) return .{ .is_member = true, .qualifier = "" };

    if (MEMBER_SUFFIX_WRAPPER_KINDS.has(pk)) {
        const gp = ts.ts_node_parent(parent);
        if (!ts.ts_node_is_null(gp)) {
            if (member_node_parts(gp)) |parts| {
                if (ts.ts_node_eq(parts.rhs, parent)) {
                    return .{
                        .is_member = true,
                        .qualifier = qualifier_text_of(parts.lhs, source, rule),
                    };
                }
            }
        }
        return .{ .is_member = true, .qualifier = "" };
    }

    if (REF_MEMBER_KINDS.has(pk)) {
        const parts = member_node_parts(parent) orelse
            return .{ .is_member = true, .qualifier = "" };
        if (!ts.ts_node_eq(parts.rhs, node)) return .{};
        return .{
            .is_member = true,
            .qualifier = qualifier_text_of(parts.lhs, source, rule),
        };
    }

    if (CALL_NODE_KINDS.has(pk)) {
        const recv_fields = [_][]const u8{ "object", "scope", "receiver" };
        const method_fields = [_][]const u8{ "name", "method" };
        var is_method = false;
        for (method_fields) |mf| {
            const ch = ts.ts_node_child_by_field_name(parent, mf.ptr, @intCast(mf.len));
            if (!ts.ts_node_is_null(ch) and ts.ts_node_eq(ch, node)) {
                is_method = true;
                break;
            }
        }
        if (!is_method) return .{};
        for (recv_fields) |rf| {
            const recv = ts.ts_node_child_by_field_name(parent, rf.ptr, @intCast(rf.len));
            if (!ts.ts_node_is_null(recv) and !ts.ts_node_eq(recv, node)) {
                return .{
                    .is_member = true,
                    .qualifier = qualifier_text_of(recv, source, rule),
                };
            }
        }
    }

    return .{};
}

const CALLEE_UNWRAP_DEPTH_MAX: u32 = 8;

fn unwrap_callee_target(node: ts.Node) ts.Node {
    var cur = node;
    var depth: u32 = 0;
    while (depth < CALLEE_UNWRAP_DEPTH_MAX) : (depth += 1) {
        if (!CALLEE_WRAPPER_KINDS.has(ts.kind(cur))) break;
        const count = ts.ts_node_named_child_count(cur);
        if (count == 0) break;
        cur = ts.ts_node_named_child(cur, count - 1);
    }
    return cur;
}

const CALLEE_LEADING_KEYWORDS = [_][]const u8{
    "try",
    "await",
    "comptime",
    "nosuspend",
    "catch",
};

fn is_callee_kw_sep(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or
        c == '!' or c == '~' or c == '&' or c == '*';
}

fn strip_leading_callee_ops(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    var steps: u32 = 0;
    while (s.len > 0 and steps < CALLEE_UNWRAP_DEPTH_MAX) : (steps += 1) {
        if (s[0] == '*' or s[0] == '&' or s[0] == '!' or s[0] == '~') {
            s = std.mem.trimStart(u8, s[1..], " \t\r\n");
            continue;
        }
        var stripped_kw = false;
        for (CALLEE_LEADING_KEYWORDS) |kw| {
            if (s.len > kw.len and
                std.mem.startsWith(u8, s, kw) and
                is_callee_kw_sep(s[kw.len]))
            {
                s = std.mem.trimStart(u8, s[kw.len..], " \t\r\n");
                stripped_kw = true;
                break;
            }
        }
        if (!stripped_kw) break;
    }
    return s;
}

fn member_suffix_of(target: ts.Node, source: []const u8) ?[]const u8 {
    const member_fields = [_][]const u8{ "member", "field", "property", "attribute", "name" };
    var member: ?ts.Node = null;
    for (member_fields) |f| {
        const ch = ts.ts_node_child_by_field_name(target, f.ptr, @intCast(f.len));
        if (!ts.ts_node_is_null(ch)) {
            member = ch;
            break;
        }
    }
    const member_node = member orelse blk: {
        const count = ts.ts_node_named_child_count(target);
        if (count < 2) return null;
        const last = ts.ts_node_named_child(target, count - 1);
        if (!MEMBER_EXPR_KINDS.has(ts.kind(target)) and !is_identifier_kind(ts.kind(last))) {
            return null;
        }
        break :blk last;
    };
    const m_text = strip_leading_callee_ops(ts.text(member_node, source));
    if (m_text.len == 0 or std.mem.findAny(u8, m_text, "(\r\n") != null) return null;
    const m_start = ts.ts_node_start_byte(member_node);
    const m_end = ts.ts_node_end_byte(member_node);
    if (m_start > 0 and m_end <= source.len and source[m_start - 1] == '.') {
        return source[m_start - 1 .. m_end];
    }
    return m_text;
}

fn member_suffix_from_target(target: ts.Node, text: []const u8, source: []const u8) ?[]const u8 {
    const t_start = ts.ts_node_start_byte(target);
    const t_end = ts.ts_node_end_byte(target);
    if (t_start > 0 and t_end <= source.len) {
        if (source[t_start - 1] == '.') return source[t_start - 1 .. t_end];
        if (t_start >= 2 and
            ((source[t_start - 2] == '-' and source[t_start - 1] == '>') or
                (source[t_start - 2] == ':' and source[t_start - 1] == ':')))
        {
            return source[t_start - 2 .. t_end];
        }
    }
    return text;
}

fn callee_of(node: ts.Node, kind: []const u8, source: []const u8) ?[]const u8 {
    const fields = [_][]const u8{ "function", "method", "name", "macro", "constructor" };
    var raw_target: ?ts.Node = null;
    for (fields) |f| {
        const child = ts.ts_node_child_by_field_name(node, f.ptr, @intCast(f.len));
        if (!ts.ts_node_is_null(child)) {
            raw_target = child;
            break;
        }
    }
    if (raw_target == null and ts.ts_node_named_child_count(node) > 0 and
        CALL_NODE_KINDS.get(kind) != .new_expr)
    {
        raw_target = ts.ts_node_named_child(node, 0);
    }
    const target = unwrap_callee_target(raw_target orelse return null);
    const text = strip_leading_callee_ops(ts.text(target, source));
    if (text.len == 0) return null;

    // Compose receiver + target generically when the grammar separates them into sibling fields
    // (e.g. object+name, scope+name, receiver+method).
    const recv_fields = [_][]const u8{ "object", "scope", "receiver" };
    for (recv_fields) |rf| {
        const recv = ts.ts_node_child_by_field_name(node, rf.ptr, @intCast(rf.len));
        if (!ts.ts_node_is_null(recv)) {
            const r_start = ts.ts_node_start_byte(recv);
            const t_end = ts.ts_node_end_byte(target);
            if (r_start < t_end and t_end <= source.len) {
                const full = strip_leading_callee_ops(source[r_start..t_end]);
                if (full.len > 0 and std.mem.findAny(u8, full, "(\r\n") == null) return full;
                if (std.mem.findAny(u8, text, "(\r\n") == null) {
                    return member_suffix_from_target(target, text, source);
                }
            }
            break;
        }
    }

    // Compose receiver + target when a member expression wraps the call node as a non-first child.
    if (std.mem.findAny(u8, text, "(\r\n") == null) {
        const parent = ts.ts_node_parent(node);
        if (!ts.ts_node_is_null(parent) and
            MEMBER_EXPR_KINDS.has(ts.kind(parent)) and
            ts.ts_node_named_child_count(parent) >= 2 and
            !ts.ts_node_eq(ts.ts_node_named_child(parent, 0), node))
        {
            const p_start = ts.ts_node_start_byte(parent);
            const t_end = ts.ts_node_end_byte(target);
            if (p_start < t_end and t_end <= source.len) {
                const full = strip_leading_callee_ops(source[p_start..t_end]);
                if (full.len > 0 and std.mem.findAny(u8, full, "(\r\n") == null) return full;
                return member_suffix_from_target(target, text, source);
            }
        }
        return text;
    }
    return member_suffix_of(target, source);
}

const STRING_NODE_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "string", {} },
    .{ "string_literal", {} },
    .{ "multiline_string_literal", {} },
    .{ "interpreted_string_literal", {} },
    .{ "raw_string_literal", {} },
    .{ "template_string", {} },
    .{ "raw_string", {} },
    .{ "quoted_string", {} },
});

fn is_string_node(kind: []const u8) bool {
    return STRING_NODE_KINDS.has(kind);
}

fn string_has_interpolation(node: ts.Node) bool {
    const count = ts.ts_node_named_child_count(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ck = ts.kind(ts.ts_node_named_child(node, i));
        if (std.mem.find(u8, ck, "interpolat") != null or
            std.mem.find(u8, ck, "substitution") != null)
        {
            return true;
        }
    }
    return false;
}

pub fn unquote_string(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len == 0) return "";
    // Zig multiline string (`\\...`)
    if (std.mem.startsWith(u8, raw, "\\\\")) {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, raw, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) try out.append(arena, '\n');
            first = false;
            const trimmed = std.mem.trimStart(u8, line, " \t");
            const body = if (std.mem.startsWith(u8, trimmed, "\\\\")) trimmed[2..] else trimmed;
            try out.appendSlice(arena, std.mem.trimEnd(u8, body, "\r"));
        }
        return out.items;
    }
    // Python triple-quoted strings
    if (raw.len >= 6 and
        ((std.mem.startsWith(u8, raw, "\"\"\"") and std.mem.endsWith(u8, raw, "\"\"\"")) or
            (std.mem.startsWith(u8, raw, "'''") and std.mem.endsWith(u8, raw, "'''"))))
    {
        return raw[3 .. raw.len - 3];
    }
    // Rust raw strings: r"...", r#"..."#
    if (raw.len >= 3 and raw[0] == 'r' and (raw[1] == '"' or raw[1] == '#')) {
        var hashes: usize = 0;
        while (1 + hashes < raw.len and raw[1 + hashes] == '#') hashes += 1;
        const start = 1 + hashes;
        if (start < raw.len and raw[start] == '"' and raw.len >= start + 2 + hashes) {
            return raw[start + 1 .. raw.len - 1 - hashes];
        }
    }
    // Standard single/double/backtick quotes
    if (raw.len >= 2) {
        const first = raw[0];
        const last = raw[raw.len - 1];
        if ((first == '"' and last == '"') or
            (first == '\'' and last == '\'') or
            (first == '`' and last == '`'))
        {
            return raw[1 .. raw.len - 1];
        }
    }
    return raw;
}

fn classify_comment(kind: []const u8, text: []const u8) CommentKind {
    if (std.mem.find(u8, kind, "doc") != null) return .doc;
    if (std.mem.startsWith(u8, text, "///") or
        std.mem.startsWith(u8, text, "//!") or
        std.mem.startsWith(u8, text, "/**") or
        std.mem.startsWith(u8, text, "/*!") or
        std.mem.startsWith(u8, text, "---"))
    {
        return .doc;
    }
    if (std.mem.find(u8, kind, "block") != null or
        std.mem.startsWith(u8, text, "/*") or
        std.mem.startsWith(u8, text, "--[[") or
        std.mem.startsWith(u8, text, "<!--"))
    {
        return .block;
    }
    return .line;
}

/// An import row for an import node, with its line facts. The line facts scan the line, so they
/// are made only for a node that is an import: this runs for every node of a tree.
fn extract_import_node(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    kind: []const u8,
    builtin: grammars.Builtin,
    rule: ?*const import_config.LangRule,
) Allocator.Error!?ImportRow {
    var row = (try import_node_row(arena, path, source, node, kind, builtin, rule)) orelse
        return null;
    row.line = ts.ts_node_start_point(node).row + 1;
    row.text = line_text_at_byte(source, ts.ts_node_start_byte(node));
    return row;
}

fn import_node_row(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    kind: []const u8,
    builtin: grammars.Builtin,
    rule: ?*const import_config.LangRule,
) Allocator.Error!?ImportRow {
    if (rule) |r| {
        if (r.has_import_node(kind)) {
            const target = (try extract_rule_import_target(arena, node, source, r)) orelse
                return null;
            return .{
                .path = path,
                .line = 0,
                .target = target,
                .alias = "",
                .text = "",
                .kind = .import,
            };
        }
    }
    const ImportNodeKind = enum {
        builtin_function,
        import_spec,
        use_declaration,
        import_statement,
        export_statement,
        call_expression,
        import_from_statement,
        preproc_include,
        function_call,
        import_declaration,
        using_directive,
        namespace_use_declaration,
        call,
    };
    const import_kind = std.meta.stringToEnum(ImportNodeKind, kind) orelse return null;
    const RequireCallee = enum { import, require, require_relative };
    switch (builtin) {
        .zig => {
            if (import_kind != .builtin_function) return null;
            const raw = ts.text(node, source);
            if (!std.mem.startsWith(u8, raw, "@import")) return null;
            const target = try first_string_child(arena, node, source) orelse return null;
            const alias = zig_import_alias(node, source);
            return .{
                .path = path,
                .line = 0,
                .target = target,
                .alias = alias,
                .text = "",
                .kind = .zig_import,
            };
        },
        .go => {
            if (import_kind != .import_spec) return null;
            const path_node = ts.ts_node_child_by_field_name(node, "path", 4);
            if (ts.ts_node_is_null(path_node)) return null;
            const name_node = ts.ts_node_child_by_field_name(node, "name", 4);
            return .{
                .path = path,
                .line = 0,
                .target = try unquote_string(arena, ts.text(path_node, source)),
                .alias = if (!ts.ts_node_is_null(name_node)) ts.text(name_node, source) else "",
                .text = "",
                .kind = .import,
            };
        },
        .rust => {
            if (import_kind != .use_declaration) return null;
            const arg = ts.ts_node_child_by_field_name(node, "argument", 8);
            const raw = if (!ts.ts_node_is_null(arg))
                ts.text(arg, source)
            else
                ts.text(node, source);
            return .{
                .path = path,
                .line = 0,
                .target = std.mem.trim(u8, raw, " \t\r\n;"),
                .alias = "",
                .text = "",
                .kind = .use,
            };
        },
        .python => {
            if (import_kind == .import_statement) {
                const name_n = ts.ts_node_child_by_field_name(node, "name", 4);
                const raw = if (!ts.ts_node_is_null(name_n))
                    ts.text(name_n, source)
                else
                    ts.text(node, source);
                return .{
                    .path = path,
                    .line = 0,
                    .target = std.mem.trim(u8, raw, " \t\r\n"),
                    .alias = "",
                    .text = "",
                    .kind = .import,
                };
            }
            if (import_kind == .import_from_statement) {
                const mod = ts.ts_node_child_by_field_name(node, "module_name", 11);
                const raw = if (!ts.ts_node_is_null(mod))
                    ts.text(mod, source)
                else
                    ts.text(node, source);
                return .{
                    .path = path,
                    .line = 0,
                    .target = std.mem.trim(u8, raw, " \t\r\n"),
                    .alias = "",
                    .text = "",
                    .kind = .import,
                };
            }
            return null;
        },
        .javascript, .typescript, .tsx => {
            if (import_kind == .import_statement or import_kind == .export_statement) {
                const src_n = ts.ts_node_child_by_field_name(node, "source", 6);
                if (ts.ts_node_is_null(src_n)) return null;
                return .{
                    .path = path,
                    .line = 0,
                    .target = try unquote_string(arena, ts.text(src_n, source)),
                    .alias = "",
                    .text = "",
                    .kind = if (import_kind == .export_statement) .export_from else .import,
                };
            }
            if (import_kind == .call_expression) {
                const callee = callee_of(node, kind, source) orelse return null;
                const known = std.meta.stringToEnum(RequireCallee, callee) orelse return null;
                const callee_kind: ImportKind = switch (known) {
                    .import => .dynamic,
                    .require => .require,
                    .require_relative => return null,
                };
                const target = try first_string_child(arena, node, source) orelse return null;
                return .{
                    .path = path,
                    .line = 0,
                    .target = target,
                    .alias = "",
                    .text = "",
                    .kind = callee_kind,
                };
            }
            return null;
        },
        .c, .cpp => {
            if (import_kind != .preproc_include) return null;
            const path_n = ts.ts_node_child_by_field_name(node, "path", 4);
            if (ts.ts_node_is_null(path_n)) return null;
            const raw = std.mem.trim(u8, ts.text(path_n, source), " \t\"<>");
            return .{
                .path = path,
                .line = 0,
                .target = raw,
                .alias = "",
                .text = "",
                .kind = .include,
            };
        },
        .lua => {
            if (import_kind != .function_call) return null;
            const callee = callee_of(node, kind, source) orelse return null;
            if (std.meta.stringToEnum(RequireCallee, callee) != .require) return null;
            const target = try first_string_child(arena, node, source) orelse return null;
            return .{
                .path = path,
                .line = 0,
                .target = target,
                .alias = "",
                .text = "",
                .kind = .require,
            };
        },
        .java => {
            if (import_kind != .import_declaration) return null;
            return .{
                .path = path,
                .line = 0,
                .target = std.mem.trim(u8, ts.text(node, source), " \t\r\n;"),
                .alias = "",
                .text = "",
                .kind = .import,
            };
        },
        .csharp => {
            if (import_kind != .using_directive) return null;
            return .{
                .path = path,
                .line = 0,
                .target = std.mem.trim(u8, ts.text(node, source), " \t\r\n;"),
                .alias = "",
                .text = "",
                .kind = .using,
            };
        },
        .php => {
            if (import_kind != .namespace_use_declaration) return null;
            return .{
                .path = path,
                .line = 0,
                .target = std.mem.trim(u8, ts.text(node, source), " \t\r\n;"),
                .alias = "",
                .text = "",
                .kind = .use,
            };
        },
        .ruby => {
            if (import_kind != .call) return null;
            const callee = callee_of(node, kind, source) orelse return null;
            const callee_kind = std.meta.stringToEnum(RequireCallee, callee) orelse return null;
            if (callee_kind == .import) return null;
            const target = try first_string_child(arena, node, source) orelse return null;
            return .{
                .path = path,
                .line = 0,
                .target = target,
                .alias = "",
                .text = "",
                .kind = .require,
            };
        },
        else => return null,
    }
}

fn extract_rule_import_target(
    arena: Allocator,
    node: ts.Node,
    source: []const u8,
    rule: *const import_config.LangRule,
) Allocator.Error!?[]const u8 {
    for (rule.target_fields) |field| {
        const ch = ts.ts_node_child_by_field_name(node, field.ptr, @intCast(field.len));
        if (ts.ts_node_is_null(ch)) continue;
        if (try first_string_child(arena, ch, source)) |str| return str;
        const raw = std.mem.trim(u8, ts.text(ch, source), " \t\r\n;");
        if (raw.len > 0) return raw;
    }
    return try first_string_child(arena, node, source);
}

fn normalize_import_target(raw: []const u8, rule: *const import_config.LangRule) []const u8 {
    var out = std.mem.trim(u8, raw, " \t\r\n;");
    for (rule.strip_prefixes) |prefix| {
        if (prefix.len > 0 and std.mem.startsWith(u8, out, prefix)) {
            out = std.mem.trim(u8, out[prefix.len..], " \t\r\n;");
            break;
        }
    }
    return out;
}
fn apply_import_alias_rule(
    node: ts.Node,
    source: []const u8,
    row: *ImportRow,
    rule: *const import_config.LangRule,
) void {
    if (row.alias.len > 0) return;
    if (rule.alias_fields.len == 0 and rule.alias_nodes.len == 0) return;

    var cursor = ts.ts_tree_cursor_new(node);
    defer ts.ts_tree_cursor_delete(&cursor);
    var visited: u32 = 0;
    walk: while (visited < 32) : (visited += 1) {
        const cur = ts.ts_tree_cursor_current_node(&cursor);
        const cur_kind = ts.kind(cur);
        const is_stop = slice_contains(rule.alias_stop_nodes, cur_kind);
        if (is_stop and ts.ts_node_eq(cur, node)) return;
        if (!is_stop) {
            for (rule.alias_fields) |field| {
                const alias_n = ts.ts_node_child_by_field_name(cur, field.ptr, @intCast(field.len));
                if (!ts.ts_node_is_null(alias_n)) {
                    row.alias = std.mem.trim(u8, ts.text(alias_n, source), " \t\r\n");
                    if (rule.unwrap_alias_target) {
                        if (unwrap_target_node(cur, alias_n, rule.target_fields)) |target_n| {
                            row.target = std.mem.trim(u8, ts.text(target_n, source), " \t\r\n;");
                        }
                    }
                    return;
                }
            }
            if (slice_contains(rule.alias_nodes, cur_kind)) {
                if (first_named_child(cur, null)) |id_n| {
                    row.alias = std.mem.trim(u8, ts.text(id_n, source), " \t\r\n");
                    return;
                }
            }
            if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        }
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
            if (ts.ts_node_eq(ts.ts_tree_cursor_current_node(&cursor), node)) break :walk;
        }
    }
}

fn unwrap_target_node(
    cur: ts.Node,
    alias_n: ts.Node,
    target_fields: []const []const u8,
) ?ts.Node {
    for (target_fields) |field| {
        const target_n = ts.ts_node_child_by_field_name(cur, field.ptr, @intCast(field.len));
        if (!ts.ts_node_is_null(target_n)) return target_n;
    }
    if (target_fields.len == 0) {
        return first_named_child(cur, alias_n);
    }
    return null;
}

fn first_named_child(node: ts.Node, skip: ?ts.Node) ?ts.Node {
    const count = ts.ts_node_named_child_count(node);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const child = ts.ts_node_named_child(node, i);
        if (ts.ts_node_is_null(child)) continue;
        if (skip) |s| {
            if (ts.ts_node_eq(child, s)) continue;
        }
        return child;
    }
    return null;
}

fn slice_contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn first_string_child(
    arena: Allocator,
    node: ts.Node,
    source: []const u8,
) Allocator.Error!?[]const u8 {
    var cursor = ts.ts_tree_cursor_new(node);
    defer ts.ts_tree_cursor_delete(&cursor);
    var visited: u32 = 0;
    walk: while (visited < 64) : (visited += 1) {
        const cur = ts.ts_tree_cursor_current_node(&cursor);
        if (is_string_node(ts.kind(cur))) {
            return try unquote_string(arena, ts.text(cur, source));
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
            if (ts.ts_node_eq(ts.ts_tree_cursor_current_node(&cursor), node)) break :walk;
        }
    }
    return null;
}

const ZIG_ALIAS_NODES = std.StaticStringMap(enum {
    variable_declaration,
    identifier,
    stop,
}).initComptime(.{
    .{ "variable_declaration", .variable_declaration },
    .{ "identifier", .identifier },
    .{ "call_expression", .stop },
    .{ "arguments", .stop },
    .{ "parameter", .stop },
    .{ "function_declaration", .stop },
});

fn zig_import_alias(node: ts.Node, source: []const u8) []const u8 {
    var cur = ts.ts_node_parent(node);
    var depth: u32 = 0;
    while (!ts.ts_node_is_null(cur) and depth < 4) : (depth += 1) {
        if (ZIG_ALIAS_NODES.get(ts.kind(cur))) |kind| switch (kind) {
            .stop => return "",
            .variable_declaration => {
                const count = ts.ts_node_named_child_count(cur);
                for (0..count) |i| {
                    const ch = ts.ts_node_named_child(cur, @intCast(i));
                    if (ZIG_ALIAS_NODES.get(ts.kind(ch)) == .identifier) {
                        return ts.text(ch, source);
                    }
                }
                return "";
            },
            .identifier => {},
        };
        cur = ts.ts_node_parent(cur);
    }
    return "";
}

const IDENT_NODE_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "identifier", {} },
    .{ "type_identifier", {} },
    .{ "field_identifier", {} },
    .{ "property_identifier", {} },
    .{ "constant", {} },
    .{ "shorthand_field_identifier", {} },
});

fn is_identifier_kind(kind: []const u8) bool {
    return IDENT_NODE_KINDS.has(kind);
}

fn is_identifier_node(
    node: ts.Node,
    kind: []const u8,
    rule: ?*const import_config.LangRule,
) bool {
    if (IDENT_NODE_KINDS.has(kind)) return true;
    if (rule) |r| {
        if (slice_contains(r.ref_ident_nodes, kind)) return true;
        if (r.ref_ident_parents.len > 0) {
            const parent = ts.ts_node_parent(node);
            if (!ts.ts_node_is_null(parent) and
                slice_contains(r.ref_ident_parents, ts.kind(parent)))
            {
                return true;
            }
        }
    }
    return false;
}

const NON_DEF_PARENT_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "field_expression", {} },
    .{ "member_expression", {} },
    .{ "attribute", {} },
    .{ "selector_expression", {} },
    .{ "scoped_identifier", {} },
    .{ "qualified_identifier", {} },
    .{ "field_access", {} },
    .{ "navigation_expression", {} },
    .{ "call_expression", {} },
    .{ "call", {} },
    .{ "function_call", {} },
    .{ "method_invocation", {} },
    .{ "invocation_expression", {} },
    .{ "arguments", {} },
    .{ "argument_list", {} },
    .{ "parameter", {} },
    .{ "formal_parameter", {} },
    .{ "parameters", {} },
    .{ "pointer_type", {} },
    .{ "slice_type", {} },
    .{ "array_type", {} },
    .{ "optional_type", {} },
    .{ "nullable_type", {} },
    .{ "error_union_type", {} },
    .{ "generic_type", {} },
    .{ "type_arguments", {} },
    .{ "return_statement", {} },
    .{ "binary_expression", {} },
    .{ "unary_expression", {} },
    .{ "initializer_list", {} },
    .{ "struct_initializer", {} },
    .{ "array_initializer", {} },
});

const BINDING_DECL_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "variable_declaration", {} },
    .{ "variable_declarator", {} },
    .{ "const_item", {} },
    .{ "let_declaration", {} },
    .{ "assignment", {} },
    .{ "short_var_declaration", {} },
    .{ "function_declaration", {} },
    .{ "function_prototype", {} },
    .{ "function_definition", {} },
    .{ "function_item", {} },
});

const QUALIFIED_DEF_DEPTH_MAX: u8 = 8;

const QUALIFIED_DEF_GRANDPARENT_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "function_declarator", {} },
    .{ "function_definition", {} },
    .{ "method_declaration", {} },
});

fn is_qualified_scope_kind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "qualified_identifier") or
        std.mem.eql(u8, kind, "scoped_identifier");
}

fn is_qualified_def_name(node: ts.Node, parent: ts.Node, parent_kind: []const u8) bool {
    if (!is_qualified_scope_kind(parent_kind)) return false;
    var cur = node;
    var anc = parent;
    var depth: u8 = 0;
    while (depth < QUALIFIED_DEF_DEPTH_MAX) : (depth += 1) {
        const count = ts.ts_node_named_child_count(anc);
        if (count == 0) return false;
        const last = ts.ts_node_named_child(anc, count - 1);
        if (!ts.ts_node_eq(last, cur)) return false;
        const next = ts.ts_node_parent(anc);
        if (ts.ts_node_is_null(next)) return false;
        const next_kind = ts.kind(next);
        if (is_qualified_scope_kind(next_kind)) {
            cur = anc;
            anc = next;
            continue;
        }
        return QUALIFIED_DEF_GRANDPARENT_KINDS.has(next_kind);
    }
    return false;
}

fn is_def_binding_node(node: ts.Node, rule: ?*const import_config.LangRule) bool {
    const parent = ts.ts_node_parent(node);
    if (ts.ts_node_is_null(parent)) return true;
    const pk = ts.kind(parent);
    if (is_qualified_def_name(node, parent, pk)) return true;
    if (NON_DEF_PARENT_KINDS.has(pk)) return false;
    const is_rule_decl = if (rule) |r| slice_contains(r.def_decl_nodes, pk) else false;
    if (BINDING_DECL_KINDS.has(pk) or is_rule_decl) {
        const name_n = ts.ts_node_child_by_field_name(parent, "name", 4);
        if (!ts.ts_node_is_null(name_n)) return ts.ts_node_eq(name_n, node);
        const decl_n = ts.ts_node_child_by_field_name(parent, "declarator", 10);
        if (!ts.ts_node_is_null(decl_n)) return ts.ts_node_eq(decl_n, node);
        const type_n = ts.ts_node_child_by_field_name(parent, "type", 4);
        if (!ts.ts_node_is_null(type_n) and ts.ts_node_eq(type_n, node)) return false;
        const count = ts.ts_node_named_child_count(parent);
        for (0..count) |i| {
            const ch = ts.ts_node_named_child(parent, @intCast(i));
            if (is_identifier_node(ch, ts.kind(ch), rule)) return ts.ts_node_eq(ch, node);
        }
    }
    return true;
}

fn classify_ref(
    node: ts.Node,
    defs: []const Finder.Def,
    line: u32,
    name: []const u8,
    rule: ?*const import_config.LangRule,
) RefKind {
    const parent = ts.ts_node_parent(node);
    if (is_def_binding_node(node, rule)) {
        if (!ts.ts_node_is_null(parent)) {
            if (rule) |r| {
                if (slice_contains(r.def_decl_nodes, ts.kind(parent))) return .definition;
            }
        }
        for (defs) |def| {
            if (def.first == line and std.mem.eql(u8, def.name, name)) return .definition;
        }
    }
    if (!ts.ts_node_is_null(parent)) {
        const pk = ts.kind(parent);
        if (is_call_node(pk)) {
            const fn_n = ts.ts_node_child_by_field_name(parent, "function", 8);
            if (!ts.ts_node_is_null(fn_n) and ts.ts_node_eq(fn_n, node)) return .call;
            if (ts.ts_node_named_child_count(parent) > 0 and
                ts.ts_node_eq(ts.ts_node_named_child(parent, 0), node)) return .call;
        }
        const gp = ts.ts_node_parent(parent);
        if (!ts.ts_node_is_null(gp) and is_call_node(ts.kind(gp))) {
            const fn_n = ts.ts_node_child_by_field_name(gp, "function", 8);
            if (!ts.ts_node_is_null(fn_n) and ts.ts_node_eq(fn_n, parent)) return .call;
        }
    }
    return .use;
}

/// Fast byte-level prefilter: returns false only when `extract_import_node` for `builtin`
/// is guaranteed to return 0 rows on `source`.
pub fn has_possible_imports(
    builtin: grammars.Builtin,
    source: []const u8,
    config: ?*const import_config.ImportConfig,
) bool {
    const rule: ?import_config.LangRule = if (config) |cfg|
        cfg.get(@tagName(builtin))
    else
        import_config.ImportConfig.default_rule(@tagName(builtin));
    if (rule) |r| {
        if (r.import_nodes.len > 0) {
            if (r.prefilter_tokens.len == 0) return true;
            for (r.prefilter_tokens) |tok| {
                if (tok.len > 0 and std.mem.find(u8, source, tok) != null) return true;
            }
            return false;
        }
    }
    return switch (builtin) {
        .zig => std.mem.find(u8, source, "@import") != null,
        .go, .python, .java => std.mem.find(u8, source, "import") != null,
        .rust, .php => std.mem.find(u8, source, "use") != null,
        .javascript, .typescript, .tsx => std.mem.find(u8, source, "import") != null or
            std.mem.find(u8, source, "export") != null or
            std.mem.find(u8, source, "require") != null,
        .c, .cpp => std.mem.find(u8, source, "include") != null,
        .lua, .ruby => std.mem.find(u8, source, "require") != null,
        .csharp => std.mem.find(u8, source, "using") != null,
        else => false,
    };
}

/// Whether `imports.zon` (or its runtime override) declares an import rule for `builtin`.
/// Code grammars without an import rule surface an explicit note on `imports` queries.
pub fn has_import_rule(
    builtin: grammars.Builtin,
    config: ?*const import_config.ImportConfig,
) bool {
    const rule: ?import_config.LangRule = if (config) |cfg|
        cfg.get(@tagName(builtin))
    else
        import_config.ImportConfig.default_rule(@tagName(builtin));
    return if (rule) |r| r.has_imports() else false;
}

/// Amortized O(1) enclosing-definition lookup for monotonically increasing line numbers.
/// Falls back to exact linear scan if `defs` is unsorted, lines go backwards, or nesting > 64.
const EnclosingCursor = struct {
    defs: []const Finder.Def,
    sorted: bool,
    overflowed: bool = false,
    next_idx: usize = 0,
    last_line: u32 = 0,
    active: [ACTIVE_MAX]u32 = undefined,
    active_len: usize = 0,

    const ACTIVE_MAX: usize = 64;

    fn init(defs: []const Finder.Def) EnclosingCursor {
        var sorted = true;
        if (defs.len > 1) {
            for (defs[0 .. defs.len - 1], defs[1..]) |a, b| {
                if (a.first > b.first) {
                    sorted = false;
                    break;
                }
            }
        }
        return .{ .defs = defs, .sorted = sorted };
    }

    const EnclosingInfo = struct {
        name: []const u8 = "",
        enclosing_type: []const u8 = "",
    };

    fn lookup(self: *EnclosingCursor, line: u32) []const u8 {
        return self.lookup_info(line).name;
    }

    fn lookup_info(self: *EnclosingCursor, line: u32) EnclosingInfo {
        if (self.defs.len == 0) return .{};
        if (!self.sorted or self.overflowed or line < self.last_line) {
            return enclosing_info(self.defs, line);
        }
        self.last_line = line;
        while (self.next_idx < self.defs.len and self.defs[self.next_idx].first <= line) {
            const idx: u32 = @intCast(self.next_idx);
            self.next_idx += 1;
            if (self.defs[idx].last >= line) {
                if (self.active_len >= ACTIVE_MAX) {
                    self.overflowed = true;
                    return enclosing_info(self.defs, line);
                }
                self.active[self.active_len] = idx;
                self.active_len += 1;
            }
        }
        var write: usize = 0;
        var nearest: Nearest = .{};
        for (self.active[0..self.active_len]) |idx| {
            const def = self.defs[idx];
            if (def.last < line) continue;
            self.active[write] = idx;
            write += 1;
            nearest.add(def);
        }
        self.active_len = write;
        return nearest.info();
    }
};

pub fn is_enclosing_type_kind(kind: Finder.DefKind) bool {
    return switch (kind) {
        .class, .@"struct", .interface, .@"enum", .@"union", .module, .type, .section => true,
        else => false,
    };
}

/// The definition that encloses a line. Inside a function, a variable or a constant that spans
/// the line is a local and encloses nothing; two definitions with the same lines give the function.
const Nearest = struct {
    scope: Pick = .{},
    any: Pick = .{},
    type_pick: Pick = .{},
    in_function: bool = false,

    const Pick = struct {
        name: []const u8 = "",
        parent: []const u8 = "",
        kind: Finder.DefKind = .variable,
        span: u32 = std.math.maxInt(u32),
        function: bool = false,

        fn offer(pick: *Pick, def: Finder.Def, function: bool) void {
            const span = def.last - def.first;
            if (span > pick.span) return;
            if (span == pick.span and pick.function and !function) return;
            pick.* = .{
                .name = def.name,
                .parent = def.parent,
                .kind = def.kind,
                .span = span,
                .function = function,
            };
        }
    };

    fn add(nearest: *Nearest, def: Finder.Def) void {
        const function = switch (def.kind) {
            .function, .method, .procedure, .@"test" => true,
            else => false,
        };
        nearest.in_function = nearest.in_function or function;
        nearest.any.offer(def, function);
        if (def.kind != .variable and def.kind != .constant) nearest.scope.offer(def, function);
        if (is_enclosing_type_kind(def.kind)) nearest.type_pick.offer(def, false);
    }

    fn info(nearest: *const Nearest) EnclosingCursor.EnclosingInfo {
        const chosen = if (nearest.in_function) nearest.scope else nearest.any;
        const enc_type = if (nearest.type_pick.name.len > 0)
            nearest.type_pick.name
        else if (chosen.kind == .method and chosen.parent.len > 0)
            chosen.parent
        else
            "";
        return .{ .name = chosen.name, .enclosing_type = enc_type };
    }
};

fn enclosing_info(defs: []const Finder.Def, line: u32) EnclosingCursor.EnclosingInfo {
    var nearest: Nearest = .{};
    for (defs) |def| {
        if (def.first <= line and line <= def.last) nearest.add(def);
    }
    return nearest.info();
}

/// One-pass newline offset index for O(1) `line_text(line_1based)` lookups.
const LineIndex = struct {
    source: []const u8,
    starts: []const u32,

    fn build(arena: Allocator, source: []const u8) Allocator.Error!LineIndex {
        var starts: std.ArrayList(u32) = .empty;
        try starts.append(arena, 0);
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, source, pos, '\n')) |nl| {
            const next = nl + 1;
            if (next <= std.math.maxInt(u32)) {
                try starts.append(arena, @intCast(next));
            }
            pos = next;
        }
        return .{ .source = source, .starts = starts.items };
    }

    fn line_text(self: *const LineIndex, target_line: u32) []const u8 {
        if (target_line == 0 or target_line > self.starts.len) return "";
        const start: usize = self.starts[target_line - 1];
        if (start > self.source.len) return "";
        const end: usize = if (target_line < self.starts.len)
            self.starts[target_line] - 1
        else
            self.source.len;
        if (end < start) return "";
        return std.mem.trim(u8, self.source[start..end], " \t\r");
    }
};

fn line_text_at_byte(source: []const u8, byte: u32) []const u8 {
    if (byte >= source.len) return "";
    var start: usize = byte;
    while (start > 0 and source[start - 1] != '\n') start -= 1;
    var end: usize = byte;
    while (end < source.len and source[end] != '\n') end += 1;
    return std.mem.trim(u8, source[start..end], " \t\r");
}

/// Lines after the first line of a definition that `decl_line` reads for the name.
const DECL_SCAN_LINES_MAX: u32 = 16;

/// The line of a definition that holds its name: the first line from `def.first` (which may
/// be an attribute or decorator line) that holds the name as a word; `def.first` if none
/// does within `DECL_SCAN_LINES_MAX` lines.
fn decl_line_indexed(line_index: *const LineIndex, def: Finder.Def) u32 {
    if (def.name.len == 0) return def.first;
    const last = @min(def.last, def.first +| DECL_SCAN_LINES_MAX);
    var line = def.first;
    while (line <= last) : (line += 1) {
        if (has_word(line_index.line_text(line), def.name)) return line;
    }
    return def.first;
}

fn has_word(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| {
        const end = at + word.len;
        const start_ok = at == 0 or !is_word_byte(text[at - 1]);
        const end_ok = end == text.len or !is_word_byte(text[end]);
        if (start_ok and end_ok) return true;
        from = at + 1;
    }
    return false;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

// ---------------------------------------------------------------------------
// Grammar-less / parse-fallback extractors (never fail when Tree-sitter is absent)
// ---------------------------------------------------------------------------

const FALLBACK_GREP_ROWS_MAX: u32 = 32;
const GENERIC_MODIFIERS_MAX: u32 = 6;
const ENCLOSING_STACK_MAX: usize = 64;

const FallbackSyntax = enum {
    generic,
    clojure,
    elixir_ruby,
    erlang,
    ml,

    fn from_lang_id(lang_id: []const u8) FallbackSyntax {
        return FALLBACK_SYNTAX_BY_ID.get(lang_id) orelse .generic;
    }

    fn allows_hyphen(self: FallbackSyntax) bool {
        return switch (self) {
            .clojure => true,
            .generic, .elixir_ruby, .erlang, .ml => false,
        };
    }

    fn allows_bang_question(self: FallbackSyntax) bool {
        return switch (self) {
            .clojure, .elixir_ruby => true,
            .generic, .erlang, .ml => false,
        };
    }
};

const FALLBACK_SYNTAX_BY_ID = std.StaticStringMap(FallbackSyntax).initComptime(.{
    .{ "clojure", .clojure },
    .{ "elixir", .elixir_ruby },
    .{ "ruby", .elixir_ruby },
    .{ "erlang", .erlang },
    .{ "ocaml", .ml },
    .{ "fsharp", .ml },
});

/// Ranking tier for a text/grep symbol fallback result across files.
pub const GrepMatchTier = enum(u8) {
    none = 0,
    any = 1,
    col0 = 2,
    def = 3,
};

/// Ranked result of `fallback_grep_symbols_ranked`.
pub const GrepSymbolsResult = struct {
    rows: []const SymbolRow,
    tier: GrepMatchTier,
};

const GENERIC_MODIFIERS = std.StaticStringMap(void).initComptime(.{
    .{ "pub", {} },
    .{ "public", {} },
    .{ "private", {} },
    .{ "protected", {} },
    .{ "internal", {} },
    .{ "fileprivate", {} },
    .{ "static", {} },
    .{ "async", {} },
    .{ "export", {} },
    .{ "default", {} },
    .{ "abstract", {} },
    .{ "sealed", {} },
    .{ "case", {} },
    .{ "open", {} },
    .{ "override", {} },
    .{ "inline", {} },
    .{ "final", {} },
    .{ "virtual", {} },
    .{ "extern", {} },
    .{ "local", {} },
    .{ "suspend", {} },
    .{ "mutating", {} },
    .{ "nonmutating", {} },
    .{ "unsafe", {} },
    .{ "partial", {} },
    .{ "readonly", {} },
    .{ "pure", {} },
    .{ "const", {} },
    .{ "comptime", {} },
});

const GENERIC_DEF_KEYWORDS = std.StaticStringMap(Finder.DefKind).initComptime(.{
    .{ "fn", .function },
    .{ "func", .function },
    .{ "function", .function },
    .{ "fun", .function },
    .{ "def", .function },
    .{ "defp", .function },
    .{ "sub", .function },
    .{ "proc", .procedure },
    .{ "method", .method },
    .{ "defmacro", .macro },
    .{ "macro", .macro },
    .{ "defmodule", .module },
    .{ "module", .module },
    .{ "namespace", .module },
    .{ "library", .module },
    .{ "class", .class },
    .{ "object", .class },
    .{ "actor", .class },
    .{ "contract", .class },
    .{ "struct", .@"struct" },
    .{ "defstruct", .@"struct" },
    .{ "record", .@"struct" },
    .{ "message", .@"struct" },
    .{ "enum", .@"enum" },
    .{ "union", .@"union" },
    .{ "interface", .interface },
    .{ "protocol", .interface },
    .{ "defprotocol", .interface },
    .{ "trait", .interface },
    .{ "service", .interface },
    .{ "type", .type },
    .{ "typealias", .type },
    .{ "newtype", .type },
    .{ "typedef", .type },
});

fn is_generic_comment(style: FallbackSyntax, line: []const u8) bool {
    if (line.len == 0) return false;
    if (std.mem.startsWith(u8, line, "//") or
        std.mem.startsWith(u8, line, "#") or
        std.mem.startsWith(u8, line, "/*") or
        std.mem.startsWith(u8, line, "*/"))
    {
        return true;
    }
    if (std.mem.startsWith(u8, line, "--")) {
        if (line.len == 2 or line[2] == ' ' or line[2] == '\t' or line[2] == '-') return true;
    }
    if (std.mem.startsWith(u8, line, "* ")) {
        if (std.mem.findScalar(u8, line, '=') == null and
            std.mem.findScalar(u8, line, ';') == null)
        {
            return true;
        }
    }
    return switch (style) {
        .clojure => line[0] == ';',
        .erlang => line[0] == '%',
        .ml => std.mem.startsWith(u8, line, "(*"),
        .generic, .elixir_ruby => false,
    };
}

fn split_source_lines(
    arena: Allocator,
    source: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (pos <= source.len) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        try out.append(arena, std.mem.trimEnd(u8, source[pos..nl], "\r"));
        if (nl >= source.len) break;
        pos = nl + 1;
    }
    return out.items;
}

/// Merges two line-sorted symbol row slices, deduplicating by line number in favor of `primary`
/// while preserving the wider `end_line` on ties so a shallower heuristic never shrinks spans.
pub fn merge_symbol_rows_by_line(
    arena: Allocator,
    primary: []const SymbolRow,
    extra: []const SymbolRow,
) Allocator.Error![]const SymbolRow {
    if (extra.len == 0) return primary;
    if (primary.len == 0) return extra;
    var out: std.ArrayList(SymbolRow) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (out.items.len < ROWS_PER_FILE_MAX and (i < primary.len or j < extra.len)) {
        if (i < primary.len and (j >= extra.len or primary[i].line < extra[j].line)) {
            try out.append(arena, primary[i]);
            i += 1;
        } else if (j < extra.len and (i >= primary.len or extra[j].line < primary[i].line)) {
            try out.append(arena, extra[j]);
            j += 1;
        } else {
            var merged = primary[i];
            const dup_line = merged.line;
            i += 1;
            while (j < extra.len and extra[j].line == dup_line) : (j += 1) {
                if (extra[j].end_line > merged.end_line) merged.end_line = extra[j].end_line;
            }
            try out.append(arena, merged);
        }
    }
    return out.items;
}

pub fn fallback_extract_symbols(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const SymbolRow {
    if (line_finder.syntax_of(path)) |syn| {
        const defs = try line_finder.defs(arena, syn, source);
        if (defs.len > 0) return extract_symbols(arena, path, source, defs, .unknown);
    }
    // Merge generic keyword heuristic with line_finder.guess_defs by line so languages with
    // mixed forms (e.g. Elixir `def` + `defp` + `defmodule`, Kotlin `class` + `fun`) keep all
    // defs while reusing `line_finder.guess_end` for full brace/header/indentation spans.
    const style = FallbackSyntax.from_lang_id(language_for_path(path).id);
    const raw_lines = try split_source_lines(arena, source);
    var generic_rows: std.ArrayList(SymbolRow) = .empty;
    for (raw_lines, 0..) |raw_line, idx| {
        if (generic_rows.items.len >= ROWS_PER_FILE_MAX) break;
        const line = std.mem.trim(u8, raw_line, " \t");
        if (generic_def_name(style, line)) |def| {
            const line_num: u32 = @intCast(idx + 1);
            const end_line: u32 = @intCast(line_finder.guess_end(raw_lines, idx + 1));
            try generic_rows.append(arena, .{
                .path = path,
                .line = line_num,
                .end_line = end_line,
                .name = def.name,
                .kind = def.kind,
                .enclosing = "",
                .signature = line,
                .text = line,
            });
        }
    }
    mark_without_tree(SymbolRow, path, generic_rows.items);
    const guessed = try line_finder.guess_defs(arena, source);
    if (guessed.len == 0) return generic_rows.items;
    const guessed_rows = try extract_symbols(arena, path, source, guessed, .unknown);
    return merge_symbol_rows_by_line(arena, generic_rows.items, guessed_rows);
}

/// Best-effort text/grep symbol fallback returning both the matched rows and their ranking tier
/// (`def` > `col0` > `any`) so callers can rank results across multiple candidate files.
pub fn fallback_grep_symbols_ranked(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
) Allocator.Error!GrepSymbolsResult {
    if (!filter.active()) return .{ .rows = &.{}, .tier = .none };
    const style = FallbackSyntax.from_lang_id(language_for_path(path).id);
    const allow_hyphen = style.allows_hyphen();
    const allow_bq = style.allows_bang_question();
    const raw_lines = try split_source_lines(arena, source);
    var def_rows: std.ArrayList(SymbolRow) = .empty;
    var col0_rows: std.ArrayList(SymbolRow) = .empty;
    var any_rows: std.ArrayList(SymbolRow) = .empty;
    for (raw_lines, 0..) |raw_line, idx| {
        if (def_rows.items.len >= FALLBACK_GREP_ROWS_MAX) break;
        const line = std.mem.trim(u8, raw_line, " \t");
        if (line.len == 0 or is_generic_comment(style, line)) continue;
        if (generic_def_name(style, line)) |def| {
            if (filter.matches(def.name)) {
                const line_num: u32 = @intCast(idx + 1);
                try def_rows.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .end_line = @intCast(line_finder.guess_end(raw_lines, idx + 1)),
                    .name = def.name,
                    .kind = def.kind,
                    .enclosing = "",
                    .signature = line,
                    .text = line,
                });
                continue;
            }
        }
        const is_unindented = raw_line.len > 0 and raw_line[0] != ' ' and raw_line[0] != '\t';
        var i: usize = 0;
        while (i < line.len) {
            if (std.ascii.isAlphabetic(line[i]) or line[i] == '_') {
                const start = i;
                while (i < line.len and is_ident_body_char(line[i], allow_hyphen)) : (i += 1) {}
                if (allow_bq and i < line.len and (line[i] == '?' or line[i] == '!')) i += 1;
                const ident = line[start..i];
                if (ident.len >= 2 and filter.matches(ident)) {
                    const is_col0 = is_unindented and start == 0;
                    const target = if (is_col0) &col0_rows else &any_rows;
                    if (target.items.len < FALLBACK_GREP_ROWS_MAX) {
                        const line_num: u32 = @intCast(idx + 1);
                        const after = std.mem.trimStart(u8, line[i..], " \t");
                        const looks_fn = is_col0 and after.len > 0 and
                            (after[0] == '(' or std.mem.startsWith(u8, after, "::") or
                                std.mem.startsWith(u8, after, "->"));
                        try target.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .end_line = @intCast(line_finder.guess_end(raw_lines, idx + 1)),
                            .name = ident,
                            .kind = if (looks_fn) .function else .variable,
                            .enclosing = "",
                            .signature = line,
                            .text = line,
                        });
                    }
                    break;
                }
            } else {
                i += 1;
            }
        }
    }
    if (def_rows.items.len > 0) return .{ .rows = def_rows.items, .tier = .def };
    if (col0_rows.items.len > 0) return .{ .rows = col0_rows.items, .tier = .col0 };
    if (any_rows.items.len > 0) return .{ .rows = any_rows.items, .tier = .any };
    return .{ .rows = &.{}, .tier = .none };
}

/// Best-effort text/grep symbol fallback for grammar-less files when heuristic def extraction
/// finds no symbol matching `filter`.
pub fn fallback_grep_symbols(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
) Allocator.Error![]const SymbolRow {
    return (try fallback_grep_symbols_ranked(arena, path, source, filter)).rows;
}

const GenericDef = struct { kind: Finder.DefKind, name: []const u8 };

fn is_ident_body_char(c: u8, allow_hyphen: bool) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or (allow_hyphen and c == '-');
}

fn read_ident(style: FallbackSyntax, s: []const u8) []const u8 {
    if (s.len == 0) return "";
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return "";
    var end: usize = 1;
    while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
    if (style.allows_bang_question() and end < s.len and (s[end] == '?' or s[end] == '!')) {
        end += 1;
    }
    return s[0..end];
}

fn read_module_ident(style: FallbackSyntax, s: []const u8) []const u8 {
    const first = read_ident(style, s);
    if (first.len == 0) return "";
    var end = first.len;
    while (end + 1 < s.len and s[end] == '.' and
        (std.ascii.isAlphabetic(s[end + 1]) or s[end + 1] == '_'))
    {
        end += 1;
        while (end < s.len and (std.ascii.isAlphanumeric(s[end]) or s[end] == '_')) end += 1;
    }
    return s[0..end];
}

fn read_lisp_ident(s: []const u8) []const u8 {
    if (s.len == 0) return "";
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return "";
    var end: usize = 1;
    while (end < s.len and is_ident_body_char(s[end], true)) end += 1;
    if (end < s.len and (s[end] == '?' or s[end] == '!')) end += 1;
    return s[0..end];
}

fn starts_with_word(s: []const u8, word: []const u8) bool {
    if (!std.mem.startsWith(u8, s, word)) return false;
    if (s.len == word.len) return true;
    const next = s[word.len];
    return !std.ascii.isAlphanumeric(next) and next != '_';
}

fn skip_angle_generics(s: []const u8) []const u8 {
    if (s.len == 0 or s[0] != '<') return s;
    var depth: u32 = 0;
    for (s, 0..) |c, idx| {
        if (c == '<') {
            depth += 1;
        } else if (c == '>') {
            depth -= 1;
            if (depth == 0) return std.mem.trimStart(u8, s[idx + 1 ..], " \t");
        }
    }
    return s;
}

fn generic_def_name(style: FallbackSyntax, line: []const u8) ?GenericDef {
    if (line.len == 0 or is_generic_comment(style, line)) return null;
    // Lisp / Clojure forms: `(defn foo ...`, `(defn- foo ...`, `(defmacro foo ...`, `(def foo ...`
    if (line[0] == '(') {
        const inner = std.mem.trimStart(u8, line[1..], " \t");
        const lisp_forms = [_]struct { kw: []const u8, kind: Finder.DefKind }{
            .{ .kw = "defn- ", .kind = .function },
            .{ .kw = "defn ", .kind = .function },
            .{ .kw = "defmacro ", .kind = .macro },
            .{ .kw = "defprotocol ", .kind = .interface },
            .{ .kw = "defrecord ", .kind = .@"struct" },
            .{ .kw = "deftype ", .kind = .type },
            .{ .kw = "def ", .kind = .variable },
        };
        for (lisp_forms) |f| {
            if (std.mem.startsWith(u8, inner, f.kw)) {
                const rest = std.mem.trimStart(u8, inner[f.kw.len..], " \t");
                const name = read_lisp_ident(rest);
                if (name.len > 0) return .{ .kind = f.kind, .name = name };
            }
        }
        return null;
    }
    // Colon-colon declaration form (e.g. `name :: proc|struct|enum|union`).
    if (std.mem.find(u8, line, "::")) |cc_idx| {
        const lhs = std.mem.trim(u8, line[0..cc_idx], " \t");
        const ident = read_ident(style, lhs);
        if (ident.len > 0 and ident.len == lhs.len) {
            const rhs = std.mem.trimStart(u8, line[cc_idx + 2 ..], " \t");
            if (starts_with_word(rhs, "proc")) return .{ .kind = .procedure, .name = ident };
            if (starts_with_word(rhs, "struct")) return .{ .kind = .@"struct", .name = ident };
            if (starts_with_word(rhs, "enum")) return .{ .kind = .@"enum", .name = ident };
            if (starts_with_word(rhs, "union")) return .{ .kind = .@"union", .name = ident };
        }
    }
    // Strip leading visibility/qualifiers (`public static async ...`) then match a def keyword.
    var rest = line;
    var mods: u32 = 0;
    while (mods < GENERIC_MODIFIERS_MAX) : (mods += 1) {
        var tok_end: usize = 0;
        while (tok_end < rest.len and
            (std.ascii.isAlphanumeric(rest[tok_end]) or rest[tok_end] == '_')) tok_end += 1;
        if (tok_end == 0 or tok_end >= rest.len) return null;
        if (rest[tok_end] != ' ' and rest[tok_end] != '\t') return null;
        const tok = rest[0..tok_end];
        const after = std.mem.trimStart(u8, rest[tok_end..], " \t");
        // `data` is a modifier in Kotlin (`data class`/`data object`), else a Haskell type def.
        if (std.mem.eql(u8, tok, "data")) {
            if (starts_with_word(after, "class") or starts_with_word(after, "object")) {
                rest = after;
                continue;
            }
            const name = read_ident(style, after);
            if (name.len > 0) return .{ .kind = .type, .name = name };
            return null;
        }
        if (GENERIC_DEF_KEYWORDS.get(tok)) |kind| {
            // Skip optional Kotlin/Swift generic params (`fun <T : Comparable<T>> foo`).
            const name_src = skip_angle_generics(after);
            const name = if (kind == .module)
                read_module_ident(style, name_src)
            else
                read_ident(style, name_src);
            if (name.len > 0) return .{ .kind = kind, .name = name };
            return null;
        }
        if (!GENERIC_MODIFIERS.has(tok)) return null;
        rest = after;
    }
    return null;
}

/// Linearly populates `row.enclosing` for line-sorted `rows` from line-sorted `defs`.
fn assign_enclosing_symbols(comptime RowT: type, defs: []const SymbolRow, rows: []RowT) void {
    if (defs.len == 0 or rows.len == 0) return;
    var active: [ENCLOSING_STACK_MAX]usize = undefined;
    var active_len: usize = 0;
    var def_idx: usize = 0;
    for (rows) |*row| {
        const line_num = row.line;
        while (def_idx < defs.len and defs[def_idx].line < line_num) : (def_idx += 1) {
            const d = defs[def_idx];
            if (d.end_line <= d.line or d.end_line < line_num) continue;
            if (active_len < ENCLOSING_STACK_MAX) {
                active[active_len] = def_idx;
                active_len += 1;
            } else {
                active[ENCLOSING_STACK_MAX - 1] = def_idx;
            }
        }
        var write_idx: usize = 0;
        var best_name: []const u8 = "";
        var best_span: u32 = std.math.maxInt(u32);
        for (active[0..active_len]) |di| {
            const d = defs[di];
            if (d.end_line < line_num) continue;
            active[write_idx] = di;
            write_idx += 1;
            const span = d.end_line - d.line;
            if (span <= best_span) {
                best_span = span;
                best_name = d.name;
            }
        }
        active_len = write_idx;
        row.enclosing = best_name;
    }
}

pub fn fallback_extract_calls(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const CallRow {
    return fallback_extract_calls_filtered(arena, path, source, .{});
}

pub fn fallback_extract_calls_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
) Allocator.Error![]const CallRow {
    return fallback_extract_calls_with_config(arena, path, source, filter, null);
}

pub fn fallback_extract_calls_with_config(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
    config: ?*const import_config.ImportConfig,
) Allocator.Error![]const CallRow {
    const style = FallbackSyntax.from_lang_id(language_for_path(path).id);
    const allow_bq = style.allows_bang_question();
    const alias_rules = if (config) |cfg|
        &cfg.alias_rules
    else
        &import_config.DEFAULT_CONFIG.alias_rules;
    const aliases = try extract_file_aliases(arena, path, source, null, alias_rules);
    var rows: std.ArrayList(CallRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (line.len > 0 and !is_generic_comment(style, line) and
            generic_def_name(style, line) == null)
        {
            var i: usize = 0;
            while (i < line.len and rows.items.len < ROWS_PER_FILE_MAX) : (i += 1) {
                if (line[i] != '(' or i == 0) continue;
                // Accept `?`/`!` only as a suffix directly before `(` in languages that allow it,
                // never as a prefix like `!isValid(x)`.
                var start = i;
                if (allow_bq and (line[start - 1] == '?' or line[start - 1] == '!')) {
                    start -= 1;
                }
                while (start > 0) {
                    const prev = line[start - 1];
                    if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '.') {
                        start -= 1;
                    } else if (prev == ':' and start >= 2 and line[start - 2] == ':') {
                        start -= 2;
                    } else {
                        break;
                    }
                }
                const cand = std.mem.trimStart(u8, line[start..i], ".:");
                if (cand.len >= 2 and !is_control_keyword(cand) and filter.matches(cand)) {
                    const target = try aliases.resolve(arena, cand);
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .callee = cand,
                        .enclosing = "",
                        .text = line,
                        .resolved_callee = target.name,
                        .resolved_path = target.path,
                    });
                }
            }
        }
        pos = next_pos;
    }
    // Languages without parenthesized calls (e.g. Shell, Makefile, Tcl) miss the `(` scan above.
    // When callers explicitly filtered by callee names, scan non-comment, non-def lines for
    // word-boundary identifier occurrences so fallback calls still return actionable rows.
    if (rows.items.len == 0 and filter.names.len > 0) {
        var f_line_num: u32 = 0;
        var f_pos: usize = 0;
        while (f_pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
            const nl = std.mem.findScalarPos(u8, source, f_pos, '\n') orelse source.len;
            const line = std.mem.trim(u8, source[f_pos..nl], " \t\r");
            f_line_num += 1;
            const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
            if (line.len > 0 and !is_generic_comment(style, line) and
                generic_def_name(style, line) == null)
            {
                for (filter.names) |needle| {
                    if (needle.len == 0) continue;
                    var search_from: usize = 0;
                    var matched_line = false;
                    while (std.mem.findPos(u8, line, search_from, needle)) |at| {
                        const before_ok = at == 0 or
                            (!std.ascii.isAlphanumeric(line[at - 1]) and line[at - 1] != '_');
                        const end_at = at + needle.len;
                        const after_ok = end_at >= line.len or
                            (!std.ascii.isAlphanumeric(line[end_at]) and line[end_at] != '_');
                        if (before_ok and after_ok) {
                            matched_line = true;
                            break;
                        }
                        search_from = at + 1;
                    }
                    if (matched_line and rows.items.len < ROWS_PER_FILE_MAX) {
                        const target = try aliases.resolve(arena, needle);
                        try rows.append(arena, .{
                            .path = path,
                            .line = f_line_num,
                            .callee = needle,
                            .enclosing = "",
                            .text = line,
                            .resolved_callee = target.name,
                            .resolved_path = target.path,
                        });
                        break;
                    }
                }
            }
            f_pos = next_pos;
        }
    }
    if (rows.items.len > 0) {
        const defs = try fallback_extract_symbols(arena, path, source);
        assign_enclosing_symbols(CallRow, defs, rows.items);
    }
    mark_without_tree(CallRow, path, rows.items);
    return rows.items;
}

const CONTROL_KEYWORDS = std.StaticStringMap(void).initComptime(.{
    .{ "if", {} },
    .{ "for", {} },
    .{ "while", {} },
    .{ "switch", {} },
    .{ "until", {} },
    .{ "unless", {} },
    .{ "return", {} },
    .{ "catch", {} },
    .{ "guard", {} },
    .{ "sizeof", {} },
    .{ "typeof", {} },
    .{ "proc", {} },
    .{ "func", {} },
    .{ "fn", {} },
});

fn is_control_keyword(s: []const u8) bool {
    return CONTROL_KEYWORDS.has(s);
}

pub fn fallback_extract_strings(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const StringRow {
    var rows: std.ArrayList(StringRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trimEnd(u8, source[pos..nl], "\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == '"') {
                const start = i;
                i += 1;
                while (i < line.len and line[i] != '"') {
                    if (line[i] == '\\' and i + 1 < line.len) i += 2 else i += 1;
                }
                if (i < line.len and line[i] == '"') {
                    const raw = line[start .. i + 1];
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .value = raw[1 .. raw.len - 1],
                        .enclosing = "",
                        .text = raw,
                    });
                    i += 1;
                    continue;
                }
            }
            i += 1;
        }
        pos = next_pos;
    }
    return rows.items;
}

pub fn fallback_extract_comments(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const CommentRow {
    var rows: std.ArrayList(CommentRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "#") or
            std.mem.startsWith(u8, line, "--") or std.mem.startsWith(u8, line, "/*"))
        {
            try rows.append(arena, .{
                .path = path,
                .line = line_num,
                .text = line,
                .enclosing = "",
                .kind = classify_comment("", line),
            });
        }
        pos = next_pos;
    }
    return rows.items;
}

/// The target of the first `import("x")` of a line; in Go that text is a static import.
fn fallback_dynamic_import(path: []const u8, line: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, path, ".go")) return null;
    const call = "import(";
    const start = std.mem.find(u8, line, call) orelse return null;
    if (start > 0 and is_fallback_ident_byte(line[start - 1])) return null;
    const argument = std.mem.trimStart(u8, line[start + call.len ..], " \t");
    const literal = extract_quoted_literal(argument) orelse return null;
    return if (literal.open_idx == 0 and literal.value.len > 0) literal.value else null;
}

pub fn fallback_extract_imports(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const ImportRow {
    var rows: std.ArrayList(ImportRow) = .empty;
    const syntax = line_finder.syntax_of(path);
    var in_go_import_block = false;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        defer pos = next_pos;

        if (line.len == 0) continue;
        if (syntax) |s| {
            if (is_fallback_comment(s, line)) continue;
        } else if (std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "# ")) {
            continue;
        }

        // Go grouped import ( ... ) block
        if (in_go_import_block) {
            if (std.mem.startsWith(u8, line, ")")) {
                in_go_import_block = false;
                continue;
            }
            if (extract_quoted_literal(line)) |q| {
                const alias = std.mem.trim(u8, line[0..q.open_idx], " \t");
                if (q.value.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = q.value,
                        .alias = alias,
                        .text = line,
                        .kind = .import,
                    });
                }
            }
            continue;
        }

        // Zig: @import("...")
        if (std.mem.find(u8, line, "@import(")) |idx| {
            if (extract_quoted_literal(line[idx + 8 ..])) |q| {
                if (q.value.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = q.value,
                        .alias = fallback_zig_alias(line[0..idx]),
                        .text = line,
                        .kind = .zig_import,
                    });
                }
            }
            continue;
        }

        // C/C++: #include "..." or #include <...>
        if (std.mem.startsWith(u8, line, "#include")) {
            const rest = std.mem.trim(u8, line[8..], " \t");
            if (rest.len >= 3 and (rest[0] == '"' or rest[0] == '<')) {
                const close: u8 = if (rest[0] == '"') '"' else '>';
                if (std.mem.findScalarPos(u8, rest, 1, close)) |end_idx| {
                    const target = rest[1..end_idx];
                    if (target.len > 0) {
                        try rows.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .target = target,
                            .alias = "",
                            .text = line,
                            .kind = .include,
                        });
                    }
                }
            }
            continue;
        }

        // Rust: use ...; or pub use ...;
        if (extract_rust_use(line)) |target| {
            try rows.append(arena, .{
                .path = path,
                .line = line_num,
                .target = target,
                .alias = "",
                .text = line,
                .kind = .use,
            });
            continue;
        }

        // Python: from <mod> import ...
        if (std.mem.startsWith(u8, line, "from ")) {
            if (std.mem.find(u8, line[5..], " import ")) |imp_idx| {
                const target = std.mem.trim(u8, line[5 .. 5 + imp_idx], " \t");
                if (target.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = target,
                        .alias = "",
                        .text = line,
                        .kind = .import,
                    });
                }
            }
            continue;
        }

        // TS/JS: import("...") in an expression
        if (fallback_dynamic_import(path, line)) |target| {
            try rows.append(arena, .{
                .path = path,
                .line = line_num,
                .target = target,
                .alias = "",
                .text = line,
                .kind = .dynamic,
            });
            continue;
        }

        // TS/JS: export ... from "..."
        if (std.mem.startsWith(u8, line, "export ")) {
            if (find_from_clause_target(line)) |target| {
                try rows.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .target = target,
                    .alias = "",
                    .text = line,
                    .kind = .export_from,
                });
            }
            continue;
        }

        // TS/JS/Lua/Ruby: require("...") or require('...')
        if (std.mem.find(u8, line, "require(")) |req_idx| {
            if (req_idx == 0 or !is_fallback_ident_byte(line[req_idx - 1])) {
                if (extract_quoted_literal(line[req_idx + 8 ..])) |q| {
                    if (q.value.len > 0) {
                        try rows.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .target = q.value,
                            .alias = "",
                            .text = line,
                            .kind = .require,
                        });
                    }
                }
            }
            continue;
        }

        // Go / TS/JS / Python: import ...
        if (std.mem.startsWith(u8, line, "import(") or std.mem.startsWith(u8, line, "import (")) {
            if (std.mem.findScalar(u8, line, ')') == null) {
                in_go_import_block = true;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "import ")) {
            const rest = std.mem.trim(u8, line[7..], " \t");
            if (find_from_clause_target(line)) |target| {
                try rows.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .target = target,
                    .alias = "",
                    .text = line,
                    .kind = .import,
                });
            } else if (extract_quoted_literal(rest)) |q| {
                const alias = std.mem.trim(u8, rest[0..q.open_idx], " \t");
                if (q.value.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = q.value,
                        .alias = alias,
                        .text = line,
                        .kind = .import,
                    });
                }
            } else {
                const raw = std.mem.trim(u8, rest, " \t;\"'");
                const before_as = if (std.mem.find(u8, raw, " as ")) |as_idx|
                    std.mem.trim(u8, raw[0..as_idx], " \t")
                else
                    raw;
                const target = if (std.mem.findScalar(u8, before_as, ',')) |comma|
                    if (std.mem.findScalar(u8, before_as[0..comma], '{') == null)
                        std.mem.trimEnd(u8, before_as[0..comma], " \t")
                    else
                        before_as
                else
                    before_as;
                if (target.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = target,
                        .alias = "",
                        .text = line,
                        .kind = .import,
                    });
                }
            }
        }
    }
    mark_without_tree(ImportRow, path, rows.items);
    return rows.items;
}

const QuotedLiteral = struct {
    open_idx: usize,
    value: []const u8,
};

fn extract_quoted_literal(text: []const u8) ?QuotedLiteral {
    for (text, 0..) |c, i| {
        if (c == '"' or c == '\'') {
            var j = i + 1;
            while (j < text.len) : (j += 1) {
                if (text[j] == '\\' and j + 1 < text.len) {
                    j += 1;
                    continue;
                }
                if (text[j] == c) {
                    return .{ .open_idx = i, .value = text[i + 1 .. j] };
                }
            }
            return null;
        }
    }
    return null;
}

fn find_from_clause_target(line: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.findPos(u8, line, pos, " from ")) |idx| {
        if (extract_quoted_literal(line[idx + 6 ..])) |q| {
            if (q.value.len > 0) return q.value;
        }
        pos = idx + 6;
    }
    return null;
}

fn fallback_zig_alias(prefix: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, prefix, " \t=");
    if (trimmed.len == 0) return "";
    var end = trimmed.len;
    while (end > 0 and !is_fallback_ident_byte(trimmed[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and is_fallback_ident_byte(trimmed[start - 1])) start -= 1;
    const name = trimmed[start..end];
    if (std.mem.eql(u8, name, "const") or
        std.mem.eql(u8, name, "pub") or
        std.mem.eql(u8, name, "var"))
    {
        return "";
    }
    return name;
}

fn extract_rust_use(line: []const u8) ?[]const u8 {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub(")) {
        const close = std.mem.findScalar(u8, rest, ')') orelse return null;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
    } else if (std.mem.startsWith(u8, rest, "pub ")) {
        rest = std.mem.trimStart(u8, rest[4..], " \t");
    }
    if (!std.mem.startsWith(u8, rest, "use ")) return null;
    const raw_target = std.mem.trim(u8, rest[4..], " \t;");
    const target = if (std.mem.findScalar(u8, raw_target, ',')) |comma|
        if (std.mem.findScalar(u8, raw_target[0..comma], '{') == null)
            std.mem.trimEnd(u8, raw_target[0..comma], " \t")
        else
            raw_target
    else
        raw_target;
    if (target.len == 0) return null;
    return target;
}

fn is_fallback_ident_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn is_fallback_comment(syntax: line_finder.Syntax, line: []const u8) bool {
    return switch (syntax) {
        .zig, .go, .js, .rust, .c, .odin => std.mem.startsWith(u8, line, "//") or
            std.mem.startsWith(u8, line, "/*"),
        .python, .shell, .ruby => std.mem.startsWith(u8, line, "#"),
        .lua => std.mem.startsWith(u8, line, "--"),
        .markdown => false,
    };
}

pub fn fallback_extract_refs(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const RefRow {
    return fallback_extract_refs_filtered(arena, path, source, .{});
}

pub fn fallback_extract_refs_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
) Allocator.Error![]const RefRow {
    const style = FallbackSyntax.from_lang_id(language_for_path(path).id);
    const allow_hyphen = style.allows_hyphen();
    const allow_bq = style.allows_bang_question();
    var rows: std.ArrayList(RefRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (line.len > 0 and !is_generic_comment(style, line)) {
            var i: usize = 0;
            while (i < line.len and rows.items.len < ROWS_PER_FILE_MAX) {
                if (std.ascii.isAlphabetic(line[i]) or line[i] == '_') {
                    const start = i;
                    while (i < line.len and is_ident_body_char(line[i], allow_hyphen)) : (i += 1) {}
                    if (allow_bq and i < line.len and (line[i] == '?' or line[i] == '!')) i += 1;
                    const ident = line[start..i];
                    if (ident.len >= 2 and filter.matches(ident)) {
                        try rows.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .name = ident,
                            .enclosing = "",
                            .kind = .use,
                            .text = line,
                        });
                    }
                } else {
                    i += 1;
                }
            }
        }
        pos = next_pos;
    }
    if (rows.items.len > 0) {
        const defs = try fallback_extract_symbols(arena, path, source);
        assign_enclosing_symbols(RefRow, defs, rows.items);
    }
    mark_without_tree(RefRow, path, rows.items);
    return rows.items;
}

test "universal: filtered refs/calls extraction finds symbols past ROWS_PER_FILE_MAX" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src_buf: std.Io.Writer.Allocating = .init(arena);
    const sw = &src_buf.writer;
    for (0..3000) |i| {
        try sw.print(
            "fn pad_{d}(a: u32, b: u32) u32 {{ const c = a + b; return c; }}\n",
            .{i},
        );
    }
    try sw.writeAll(
        "fn tail_target(x: u32) u32 { return x + 1; }\n" ++
            "pub fn caller() u32 { return tail_target(42); }\n",
    );
    const src_text = src_buf.written();

    const tree = parse_tree(.zig, src_text) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    // Unfiltered extract_refs hits ROWS_PER_FILE_MAX and misses tail_target.
    const unfiltered_refs = try extract_refs(arena, "big.zig", src_text, tree, &.{});
    try testing.expectEqual(@as(usize, ROWS_PER_FILE_MAX), unfiltered_refs.len);

    // Filtered extract_refs_filtered pushes the name filter into the walk and finds both hits.
    const filtered_refs = try extract_refs_filtered(
        arena,
        "big.zig",
        src_text,
        tree,
        &.{},
        .{ .names = &.{"tail_target"} },
    );
    try testing.expectEqual(@as(usize, 2), filtered_refs.len);
    for (filtered_refs) |rf| try testing.expectEqualStrings("tail_target", rf.name);

    // Filtered extract_calls_filtered finds the call past the padding functions.
    const filtered_calls = try extract_calls_filtered(
        arena,
        "big.zig",
        src_text,
        tree,
        &.{},
        .{ .names = &.{"tail_target"}, .suffix_match = true },
    );
    try testing.expectEqual(@as(usize, 1), filtered_calls.len);
    try testing.expectEqualStrings("tail_target", filtered_calls[0].callee);

    // Fallback extractors also push down the filter past ROWS_PER_FILE_MAX.
    const fb_refs = try fallback_extract_refs_filtered(
        arena,
        "big.txt",
        src_text,
        .{ .names = &.{"tail_target"} },
    );
    try testing.expectEqual(@as(usize, 2), fb_refs.len);
}

test "universal: zig_import_alias ignores call expressions around @import" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\const titan = @import("titan");
        \\const markdown = @import("titan").markdown;
        \\pub fn clip(s: []const u8) []const u8 {
        \\    const clipped = @import("titan").markdown.clip_utf8(s, 8);
        \\    return clipped;
        \\}
        \\
    ;
    const tree = parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const rows = try extract_imports(arena, "a.zig", src, tree, .zig);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("titan", rows[0].alias);
    try testing.expectEqualStrings("markdown", rows[1].alias);
    try testing.expectEqualStrings("", rows[2].alias);
}
test "universal: extract_calls keeps the file of the import that a call goes through" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\const std = @import("std");
        \\const ymui = @import("ymui");
        \\const server = @import("../root.zig");
        \\const finder = @import("finder.zig");
        \\const lookup = finder.lookup;
        \\fn local() void {}
        \\fn run(self: *Self) void {
        \\    server.start();
        \\    finder.find();
        \\    lookup();
        \\    ymui.draw();
        \\    std.mem.sort();
        \\    local();
        \\    self.stop();
        \\}
        \\
    ;
    const tree = parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{.{ .name = "local", .kind = .function, .first = 6, .last = 6 }};
    const calls = try extract_calls(arena, "server/src/scout/tool.zig", src, tree, &defs);
    const paths = [_][]const u8{
        "server/src/root.zig",         "server/src/scout/finder.zig",
        "server/src/scout/finder.zig", "ymui",
        "",                            "",
        "",
    };
    try testing.expectEqual(paths.len, calls.len);
    for (paths, calls) |path, call| try testing.expectEqualStrings(path, call.resolved_path);
    try testing.expectEqualStrings("server/src.start", calls[0].resolved_callee);
}
test "universal: extract_calls canonicalizes bare same-file top-level calls" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\pub fn hex(v: u32) u32 {
        \\    return v;
        \\}
        \\pub fn palette() u32 {
        \\    return hex(0xff);
        \\}
        \\
    ;
    const tree = parse_tree(.zig, src) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    const defs = [_]Finder.Def{
        .{ .name = "hex", .kind = .function, .first = 1, .last = 3 },
        .{ .name = "palette", .kind = .function, .first = 4, .last = 6 },
    };
    const calls = try extract_calls(arena, "ui/ymui/themes.zig", src, tree, &defs);
    try testing.expectEqual(@as(usize, 1), calls.len);
    try testing.expectEqualStrings("hex", calls[0].callee);
    try testing.expectEqualStrings("ui/ymui/themes.hex", calls[0].resolved_callee);
}
