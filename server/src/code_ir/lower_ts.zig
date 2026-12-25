//! The single-walk tree-sitter frontend (code-ir-design.md §4, §5.1, §11 S4). It gives the
//! rows of `lower_v0` from one cursor walk over the tree, where `lower_v0` walks the tree once
//! for each entity. A `KindTable` gives the role of each node kind of the grammar once per file
//! (an array indexed by the grammar symbol), so most nodes cost one array read. Each entity keeps
//! the limits of its own `lower_v0` walk (the subtrees that it skips, its visit count and its row
//! cap), so the rows, the truncation flags and the encoded buffer are the same bytes. `lower_v0`
//! stays the oracle of the tests and the path for a tree that passes `WALK_NODES_MAX`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const lower_v0 = @import("lower_v0.zig");
const universal = @import("../syntax/universal.zig");
const import_config = @import("../syntax/import_config.zig");
const ts = @import("../syntax/ts.zig");
const TestBlocks = @import("../syntax/test_blocks.zig");

comptime {
    _ = @import("lower_ts_test.zig");
}

const LangRule = import_config.LangRule;
const LowerRule = import_config.LowerRule;

pub const Input = lower_v0.Input;
pub const Legacy = lower_v0.Legacy;
pub const Error = lower_v0.Error;
pub const schema_hash = lower_v0.schema_hash;
pub const grammar_hash = lower_v0.grammar_hash;

/// The nodes that the shared walk visits before it gives the file to `lower_v0`. An entity that
/// skips subtrees (strings, comments, refs) reaches its `NODES_MAX` only after more nodes.
pub const WALK_NODES_MAX: u32 = 2 * universal.NODES_MAX;

/// The caps of the walk. The defaults are the caps of `lower_v0`; a test sets lower caps.
pub const Limits = struct {
    /// The nodes that the walk of each entity visits (`universal.NODES_MAX`).
    nodes_max: u32 = universal.NODES_MAX,
    /// The rows of each entity (`universal.ROWS_PER_FILE_MAX`).
    rows_max: u32 = universal.ROWS_PER_FILE_MAX,
    walk_nodes_max: u32 = WALK_NODES_MAX,
};
/// A grammar symbol is a `u16`.
const SYMBOLS_MAX: u32 = std.math.maxInt(u16) + 1;
/// The symbol of an `ERROR` node; it is not in the symbol table of the language.
const SYMBOL_ERROR: u16 = std.math.maxInt(u16);

/// What the walk does with a node of one kind. Each bit is the answer of the `universal`
/// predicate for that kind, so the walk gives the rows of the predicate.
pub const Role = bitpack struct(u8) {
    /// `call_nodes` or `new_nodes` of the rule of the path.
    call: bool = false,
    /// A string literal: the string walk does not go into it.
    string: bool = false,
    /// A comment: the comment and ref walks do not go into it.
    comment: bool = false,
    /// An identifier kind for refs (generic, or `ref_ident_nodes`).
    ref_ident: bool = false,
    /// A parent kind whose leaf children are refs (`ref_ident_parents`).
    ref_parent: bool = false,
    /// An import node of the rule of the built-in grammar (`import_nodes`, `import_rules`).
    import: bool = false,
    padding: u2 = 0,
};

/// The role of each node kind of one grammar for the rules of one file: one array read for each
/// node instead of the kind text compares of the `universal` predicates.
pub const KindTable = struct {
    roles: []const Role,
    /// The role of an `ERROR` node.
    error_role: Role,

    /// The rules that give the roles.
    pub const Rules = struct {
        /// The rule of the language of the path (calls, refs); null: the defaults.
        path_rule: ?*const LangRule,
        path_lower: *const LowerRule,
        /// The rule of the built-in grammar (imports); null: no import rows.
        import_rule: ?*const LangRule,
    };

    pub fn init(
        arena: Allocator,
        language: *const ts.Language,
        rules: Rules,
    ) Allocator.Error!KindTable {
        const count = ts.ts_language_symbol_count(language);
        assert(count <= SYMBOLS_MAX);
        const roles = try arena.alloc(Role, count);
        for (roles, 0..) |*slot, index| {
            const symbol: u16 = @intCast(index);
            slot.* = if (ts.ts_language_symbol_name(language, symbol)) |name|
                role_of(std.mem.span(name), rules)
            else
                .{};
        }
        return .{ .roles = roles, .error_role = role_of("ERROR", rules) };
    }

    pub fn role(table: *const KindTable, symbol: u16) Role {
        if (symbol < table.roles.len) return table.roles[symbol];
        if (symbol == SYMBOL_ERROR) return table.error_role;
        return .{};
    }
};

fn role_of(kind: []const u8, rules: KindTable.Rules) Role {
    var role: Role = .{
        .call = universal.is_call_node(kind, rules.path_lower),
        .string = universal.is_string_node(kind),
        .comment = std.mem.find(u8, kind, "comment") != null,
        .ref_ident = universal.is_identifier_kind(kind),
    };
    if (rules.path_rule) |rule| {
        if (universal.slice_contains(rule.ref_ident_nodes, kind)) role.ref_ident = true;
        role.ref_parent = universal.slice_contains(rule.ref_ident_parents, kind);
    }
    if (rules.import_rule) |rule| role.import = is_import_kind(rule, kind);
    return role;
}

/// The kinds for which `universal.extract_import_node` can give a row.
fn is_import_kind(rule: *const LangRule, kind: []const u8) bool {
    if (rule.has_import_node(kind)) return true;
    for (rule.lower.import_rules) |*import_rule| {
        if (std.mem.eql(u8, import_rule.node, kind)) return true;
    }
    return false;
}

/// The walk of one entity inside the shared walk.
const Stream = struct {
    visited: u32 = 0,
    /// The depth of the node whose subtree this entity does not visit; null: none.
    skip_depth: ?u32 = null,
    /// Whether the entity sees a node after the last node that it visited. The `lower_v0` walk
    /// counts a visit when its cursor moves on, so it does not count the last node of the tree.
    followed: bool = false,

    /// Whether the entity visits the node at `depth`: false inside its skipped subtree.
    fn sees(stream: *Stream, depth: u32) bool {
        if (stream.skip_depth) |skip| {
            if (depth > skip) return false;
            stream.skip_depth = null;
        }
        return true;
    }

    fn open(stream: *const Stream, rows: usize, rows_max: usize, nodes_max: u32) bool {
        return stream.visited < nodes_max and rows < rows_max;
    }

    /// True when the walk of the entity is open and visits the node at `depth`. A node that it
    /// sees after its walk closed only records that its last visit was followed.
    fn take(stream: *Stream, depth: u32, open_now: bool) bool {
        if (!stream.sees(depth)) return false;
        if (open_now) return true;
        stream.followed = true;
        return false;
    }

    fn count_visit(stream: *Stream) void {
        stream.visited += 1;
        stream.followed = false;
    }

    /// Whether the shared walk must go on for this entity: its walk is open, or it does not
    /// know yet if a node follows its last visit.
    fn pending(stream: *const Stream, open_now: bool) bool {
        return open_now or (stream.visited > 0 and !stream.followed);
    }

    /// The visit count of the `lower_v0` walk after the shared walk ended.
    fn visited_final(stream: *const Stream) u32 {
        if (stream.visited > 0 and !stream.followed) return stream.visited - 1;
        return stream.visited;
    }

    /// The truncation flag of the `lower_v0` walk after the shared walk ended.
    fn truncated(stream: *const Stream, rows: usize, limits: Limits) bool {
        return stream.visited_final() >= limits.nodes_max or rows >= limits.rows_max;
    }
};

/// The rows of all entities while the shared walk runs.
const Walk = struct {
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    table: *const KindTable,
    path_rule: ?*const LangRule,
    path_lower: *const LowerRule,
    import_rule: ?*const LangRule,
    alias_rules: *const import_config.AliasRules,
    into_lower: *const LowerRule,
    blocks: *const TestBlocks,
    /// Off for a file with no built-in grammar.
    imports_on: bool,
    /// Off when the file has no `into=` facts.
    into_on: bool,
    /// The calls and the `into=` facts read one alias map: the two rules are the same rule.
    aliases_shared: bool,
    /// The parents of refs: only a rule with `ref_ident_parents` reads the parent of a leaf.
    ref_parents_on: bool,
    limits: Limits,

    calls_walk: Stream = .{},
    refs_walk: Stream = .{},
    strings_walk: Stream = .{},
    comments_walk: Stream = .{},
    imports_walk: Stream = .{},
    aliases_walk: Stream = .{},
    into_aliases_walk: Stream = .{},

    calls_enclosing: universal.EnclosingCursor,
    refs_enclosing: universal.EnclosingCursor,
    strings_enclosing: universal.EnclosingCursor,
    comments_enclosing: universal.EnclosingCursor,

    calls: std.ArrayList(universal.CallRow) = .empty,
    refs: std.ArrayList(universal.RefRow) = .empty,
    strings: std.ArrayList(universal.StringRow) = .empty,
    comments: std.ArrayList(universal.CommentRow) = .empty,
    imports: std.ArrayList(universal.ImportRow) = .empty,
    bindings: std.ArrayList(universal.Binding) = .empty,
    aliases: universal.FileAliasMap = .{},
    into_aliases: universal.FileAliasMap = .{},

    fn rows_open(walk: *const Walk, stream: *const Stream, rows: usize) bool {
        return stream.open(rows, walk.limits.rows_max, walk.limits.nodes_max);
    }

    fn calls_open(walk: *const Walk) bool {
        return walk.rows_open(&walk.calls_walk, walk.calls.items.len);
    }

    fn refs_open(walk: *const Walk) bool {
        return walk.rows_open(&walk.refs_walk, walk.refs.items.len);
    }

    fn strings_open(walk: *const Walk) bool {
        return walk.rows_open(&walk.strings_walk, walk.strings.items.len);
    }

    fn comments_open(walk: *const Walk) bool {
        return walk.rows_open(&walk.comments_walk, walk.comments.items.len);
    }

    fn imports_open(walk: *const Walk) bool {
        return walk.rows_open(&walk.imports_walk, walk.imports.items.len);
    }

    fn aliases_open(walk: *const Walk) bool {
        const count = walk.aliases.entries.count();
        return walk.aliases_walk.open(count, universal.FILE_ALIASES_MAX, walk.limits.nodes_max);
    }

    /// Off when the file has no `into=` facts or when the call alias map serves them.
    fn into_aliases_on(walk: *const Walk) bool {
        return walk.into_on and !walk.aliases_shared;
    }

    fn into_aliases_open(walk: *const Walk) bool {
        const count = walk.into_aliases.entries.count();
        const nodes_max = walk.limits.nodes_max;
        return walk.into_aliases_walk.open(count, universal.FILE_ALIASES_MAX, nodes_max);
    }

    /// Whether an entity needs more nodes of the tree.
    fn any_pending(walk: *const Walk) bool {
        if (walk.calls_walk.pending(walk.calls_open())) return true;
        if (walk.refs_walk.pending(walk.refs_open())) return true;
        if (walk.strings_walk.pending(walk.strings_open())) return true;
        if (walk.comments_walk.pending(walk.comments_open())) return true;
        if (walk.imports_on and walk.imports_walk.pending(walk.imports_open())) return true;
        if (walk.aliases_walk.pending(walk.aliases_open())) return true;
        if (walk.into_aliases_on()) {
            return walk.into_aliases_walk.pending(walk.into_aliases_open());
        }
        return false;
    }

    /// Gives the node at `depth` to each entity whose walk is open and visits it.
    fn visit(
        walk: *Walk,
        node: ts.Node,
        depth: u32,
        child_cursor: *ts.TreeCursor,
    ) Allocator.Error!void {
        const role = walk.table.role(ts.ts_node_symbol(node));
        if (walk.calls_walk.take(depth, walk.calls_open())) {
            if (role.call) try walk.take_call(node);
            walk.calls_walk.count_visit();
        }
        if (walk.refs_walk.take(depth, walk.refs_open())) {
            try walk.take_ref(node, role, depth);
            walk.refs_walk.count_visit();
        }
        if (walk.strings_walk.take(depth, walk.strings_open())) {
            if (role.string) try walk.take_string(node, depth);
            walk.strings_walk.count_visit();
        }
        if (walk.comments_walk.take(depth, walk.comments_open())) {
            if (role.comment) try walk.take_comment(node, depth);
            walk.comments_walk.count_visit();
        }
        if (walk.imports_on and walk.imports_walk.take(depth, walk.imports_open())) {
            if (role.import) try walk.take_import(node);
            walk.imports_walk.count_visit();
        }
        if (walk.aliases_walk.take(depth, walk.aliases_open())) {
            try universal.collect_file_alias(
                walk.arena,
                &walk.aliases,
                walk.path,
                walk.source,
                node,
                walk.alias_rules,
                walk.path_lower,
                child_cursor,
            );
            walk.aliases_walk.count_visit();
        }
        if (!walk.into_aliases_on()) return;
        if (walk.into_aliases_walk.take(depth, walk.into_aliases_open())) {
            try universal.collect_file_alias(
                walk.arena,
                &walk.into_aliases,
                walk.path,
                walk.source,
                node,
                walk.alias_rules,
                walk.into_lower,
                child_cursor,
            );
            walk.into_aliases_walk.count_visit();
        }
    }

    /// A call row with the callee as its resolved callee: `resolve_calls` resolves it when the
    /// aliases of the whole file are known.
    fn take_call(walk: *Walk, node: ts.Node) Allocator.Error!void {
        const kind = ts.kind(node);
        const callee = universal.callee_of(node, kind, walk.source, walk.path_lower) orelse
            return;
        const start_line = ts.ts_node_start_point(node).row + 1;
        const start_byte = ts.ts_node_start_byte(node);
        const enclosing = walk.calls_enclosing.lookup_info(start_line);
        try walk.calls.append(walk.arena, .{
            .path = walk.path,
            .line = start_line,
            .callee = callee,
            .enclosing = enclosing.name,
            .enclosing_type = enclosing.enclosing_type,
            .text = universal.line_text_at_byte(walk.source, start_byte),
            .resolved_callee = callee,
            .resolved_path = "",
            .test_block = walk.blocks.at(start_line),
            .start_byte = start_byte,
        });
    }

    fn take_ref(walk: *Walk, node: ts.Node, role: Role, depth: u32) Allocator.Error!void {
        if (role.comment) {
            walk.refs_walk.skip_depth = depth;
            return;
        }
        if (role.string) {
            if (!universal.string_has_interpolation(node)) walk.refs_walk.skip_depth = depth;
            return;
        }
        if (ts.ts_node_child_count(node) != 0) return;
        if (!ts.ts_node_is_named(node)) return;
        if (!walk.is_ref_ident(node, role)) return;
        const name = ts.text(node, walk.source);
        if (name.len == 0) return;
        const start_line = ts.ts_node_start_point(node).row + 1;
        const start_byte = ts.ts_node_start_byte(node);
        const kind = universal.classify_ref(
            node,
            walk.refs_enclosing.defs,
            start_line,
            name,
            walk.path_rule,
            walk.path_lower,
        );
        const member = universal.ref_member_info(
            node,
            walk.source,
            walk.path_rule,
            walk.path_lower,
        );
        const enclosing = walk.refs_enclosing.lookup_info(start_line);
        try walk.refs.append(walk.arena, .{
            .path = walk.path,
            .line = start_line,
            .name = name,
            .enclosing = enclosing.name,
            .enclosing_type = enclosing.enclosing_type,
            .kind = kind,
            .text = universal.line_text_at_byte(walk.source, start_byte),
            .test_block = walk.blocks.at(start_line),
            .start_byte = start_byte,
            .is_member = member.is_member,
            .qualifier = member.qualifier,
        });
    }

    /// `universal.is_identifier_node` with the roles of the table.
    fn is_ref_ident(walk: *const Walk, node: ts.Node, role: Role) bool {
        if (role.ref_ident) return true;
        if (!walk.ref_parents_on) return false;
        const parent = ts.ts_node_parent(node);
        if (ts.ts_node_is_null(parent)) return false;
        return walk.table.role(ts.ts_node_symbol(parent)).ref_parent;
    }

    fn take_string(walk: *Walk, node: ts.Node, depth: u32) Allocator.Error!void {
        walk.strings_walk.skip_depth = depth;
        const raw = ts.text(node, walk.source);
        if (raw.len == 0) return;
        const start_line = ts.ts_node_start_point(node).row + 1;
        try walk.strings.append(walk.arena, .{
            .path = walk.path,
            .line = start_line,
            .value = try universal.unquote_string(walk.arena, raw),
            .enclosing = walk.strings_enclosing.lookup(start_line),
            .text = raw,
        });
    }

    fn take_comment(walk: *Walk, node: ts.Node, depth: u32) Allocator.Error!void {
        walk.comments_walk.skip_depth = depth;
        const raw = std.mem.trim(u8, ts.text(node, walk.source), " \t\r\n");
        if (raw.len == 0) return;
        const start_line = ts.ts_node_start_point(node).row + 1;
        try walk.comments.append(walk.arena, .{
            .path = walk.path,
            .line = start_line,
            .text = raw,
            .enclosing = walk.comments_enclosing.lookup(start_line),
            .kind = universal.classify_comment(ts.kind(node), raw),
        });
    }

    /// An import row as the `into=` walk keeps it (no test flag), with the names it binds.
    fn take_import(walk: *Walk, node: ts.Node) Allocator.Error!void {
        const found = (try universal.extract_import_node(
            walk.arena,
            walk.path,
            walk.source,
            node,
            ts.kind(node),
            walk.import_rule,
        )) orelse return;
        var row = found;
        if (walk.import_rule) |rule| {
            if (row.alias.len == 0) {
                universal.apply_import_alias_rule(node, walk.source, &row, rule);
            }
            row.target = universal.normalize_import_target(row.target, rule);
        }
        const index: u32 = @intCast(walk.imports.items.len);
        try walk.imports.append(walk.arena, row);
        if (walk.into_on) {
            try universal.bind_import(walk.arena, walk.source, node, row, index, &walk.bindings);
        }
    }

    /// The resolved callee and path of each call row, as `extract_calls_with_aliases` gives them.
    fn resolve_calls(walk: *Walk) Allocator.Error!void {
        const file_module = try universal.file_module_name(walk.arena, walk.path);
        const defs = walk.calls_enclosing.defs;
        var local_top_fns: std.hash_map.String(void) = .empty;
        if (file_module.len > 0 and defs.len > 0) {
            for (defs) |def| {
                const callable = def.kind == .function or def.kind == .method;
                if (def.parent.len == 0 and callable and def.name.len > 0) {
                    try local_top_fns.put(walk.arena, def.name, {});
                }
            }
        }
        for (walk.calls.items) |*row| {
            const target = try walk.aliases.resolve(walk.arena, row.callee);
            var resolved = target.name;
            if (local_top_fns.count() > 0 and
                std.mem.eql(u8, resolved, row.callee) and
                universal.find_first_member_sep(resolved) == null and
                std.mem.findScalar(u8, resolved, '/') == null and
                local_top_fns.contains(resolved))
            {
                resolved = try std.mem.concat(walk.arena, u8, &.{ file_module, ".", resolved });
            }
            row.resolved_callee = resolved;
            row.resolved_path = target.path;
        }
    }
};

/// Whether the call walk and the `into=` walk read the same rule, so one alias map serves both.
fn same_rule(path_rule: ?*const LangRule, import_rule: ?*const LangRule) bool {
    const path = path_rule orelse return import_rule == null;
    const imports = import_rule orelse return false;
    return std.mem.eql(u8, path.lang, imports.lang);
}

/// The rows of `lower_v0.extract_legacy` from one walk. Null: the tree passed `WALK_NODES_MAX`
/// before each entity ended its walk, so the caller takes the rows of `lower_v0`.
pub fn extract(arena: Allocator, input: Input) Allocator.Error!?Legacy {
    return extract_limited(arena, input, .{});
}

/// `extract` with the caps of `limits`.
pub fn extract_limited(arena: Allocator, input: Input, limits: Limits) Allocator.Error!?Legacy {
    const config = input.import_config;
    const source = input.content;
    const path_rule = universal.lang_rule_for_path(input.path, config);
    const path_rule_ptr: ?*const LangRule = if (path_rule) |*rule| rule else null;
    const path_lower = universal.lower_rule_of(path_rule_ptr, config);
    const import_rule: ?LangRule = if (input.builtin) |builtin| (if (config) |loaded|
        loaded.get(@tagName(builtin))
    else
        import_config.ImportConfig.default_rule(@tagName(builtin))) else null;
    const import_rule_ptr: ?*const LangRule = if (import_rule) |*rule| rule else null;
    const into_lower = universal.lower_rule_of(import_rule_ptr, config);
    const alias_rules = if (config) |loaded|
        &loaded.alias_rules
    else
        &import_config.DEFAULT_CONFIG.alias_rules;
    const table: KindTable = try .init(arena, ts.ts_tree_language(input.tree), .{
        .path_rule = path_rule_ptr,
        .path_lower = &path_lower,
        .import_rule = import_rule_ptr,
    });
    const blocks = try universal.test_blocks_with_config(
        arena,
        config,
        input.path,
        source,
        input.tree,
    );
    const ref_parents_on = if (path_rule_ptr) |rule| rule.ref_ident_parents.len > 0 else false;

    var walk: Walk = .{
        .arena = arena,
        .path = input.path,
        .source = source,
        .table = &table,
        .path_rule = path_rule_ptr,
        .path_lower = &path_lower,
        .import_rule = import_rule_ptr,
        .alias_rules = alias_rules,
        .into_lower = &into_lower,
        .blocks = &blocks,
        .imports_on = input.builtin != null,
        .into_on = input.builtin != null and input.type_nodes != null,
        .aliases_shared = same_rule(path_rule_ptr, import_rule_ptr),
        .ref_parents_on = ref_parents_on,
        .limits = limits,
        .calls_enclosing = .init(input.defs),
        .refs_enclosing = .init(input.defs),
        .strings_enclosing = .init(input.defs),
        .comments_enclosing = .init(input.defs),
    };
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(input.tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var child_cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(input.tree));
    defer ts.ts_tree_cursor_delete(&child_cursor);
    var depth: u32 = 0;
    var visited: u32 = 0;
    tree: while (walk.any_pending()) : (visited += 1) {
        if (visited >= limits.walk_nodes_max) return null;
        try walk.visit(ts.ts_tree_cursor_current_node(&cursor), depth, &child_cursor);
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) {
            depth += 1;
            continue;
        }
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :tree;
            depth -= 1;
        }
    }

    walk.aliases.lower = path_lower;
    try walk.resolve_calls();

    var into: ?universal.IntoFacts = null;
    var imports: []const universal.ImportRow = &.{};
    if (input.builtin) |builtin| {
        if (input.type_nodes) |type_nodes| {
            var into_aliases = if (walk.aliases_shared) walk.aliases else walk.into_aliases;
            into_aliases.lower = into_lower;
            const into_walk: universal.IntoWalk = .{
                .imports = walk.imports.items,
                .bindings = walk.bindings.items,
                .aliases = into_aliases,
            };
            into = try universal.finish_into_facts(arena, source, &into_walk, type_nodes);
        }
        imports = try imports_with_tests(arena, input, builtin, &blocks, walk.imports.items);
    }
    return .{
        .symbols = try universal.extract_symbols(
            arena,
            input.path,
            source,
            input.defs,
            input.tests,
        ),
        .calls = walk.calls.items,
        .calls_truncated = walk.calls_walk.truncated(walk.calls.items.len, limits),
        .refs = walk.refs.items,
        .refs_truncated = walk.refs_walk.truncated(walk.refs.items.len, limits),
        .imports = imports,
        .strings = walk.strings.items,
        .comments = walk.comments.items,
        .into = into,
    };
}

/// The import rows with the test flag of the test blocks of `builtin`, as
/// `extract_imports_with_config` gives them.
fn imports_with_tests(
    arena: Allocator,
    input: Input,
    builtin: @import("../syntax/grammars.zig").Builtin,
    path_blocks: *const TestBlocks,
    raw: []const universal.ImportRow,
) Allocator.Error![]const universal.ImportRow {
    // `test_blocks_of` reads the built-in grammar of the path: the same blocks when it is
    // `builtin`.
    const path_builtin = universal.language_for_path(input.path).builtin;
    const lang_id = @tagName(builtin);
    const config = input.import_config;
    const blocks: TestBlocks = if (path_builtin == builtin)
        path_blocks.*
    else
        try .find_with_config(arena, config, lang_id, input.tree, input.content);
    const rows = try arena.dupe(universal.ImportRow, raw);
    for (rows) |*row| row.test_block = blocks.at(row.line);
    return rows;
}

/// Lowers one file as `lower_v0.lower` does, from one walk of the tree. Null when its rows
/// cannot be encoded exactly. The caller owns the buffer (`gpa.free`); `scratch` holds the
/// scratch state.
pub fn lower(gpa: Allocator, scratch: Allocator, input: Input) Error!?[]align(8) u8 {
    return lower_limited(gpa, scratch, input, .{});
}

/// `lower` with the caps of `limits`.
pub fn lower_limited(
    gpa: Allocator,
    scratch: Allocator,
    input: Input,
    limits: Limits,
) Error!?[]align(8) u8 {
    const legacy = (try extract_limited(scratch, input, limits)) orelse
        return lower_v0.lower(gpa, scratch, input);
    return lower_v0.lower_rows(gpa, scratch, input, legacy);
}
