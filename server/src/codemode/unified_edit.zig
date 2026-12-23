//! Unified composable multi-file bulk edit engine (`edit{}`): single-step multi-file replace
//! (`find`/`with`) and multi-step bulk refactor (`steps`) behind one typed `EditMode` / `EditPlan`
//! dispatcher with Tree-sitter `kinds` classification, query `qid` path resolution, atomic
//! per-file validation, and auto-claim hooks. Single-file edits are positional (`lines`/`line`).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const languages = @import("../settings/languages.zig");
const grammars = @import("../syntax/grammars.zig");
const ts = @import("../syntax/ts.zig");
const file_helpers = @import("file_helpers.zig");
const huge_edit = @import("huge_edit.zig");
const huge_file = @import("huge_file.zig");
const surface = @import("surface.zig");
const edit_match = @import("../harness/edit_match.zig");
const model_text = @import("../harness/model_text.zig");
const repo_query = @import("../scout/repo_query.zig");
const Failure = file_helpers.Failure;
const Files = file_helpers.Files;
const Kind = file_helpers.Kind;
const Outcome = file_helpers.Outcome;
const Step = file_helpers.Step;
const Insert = file_helpers.Insert;

/// The most bytes of a glob: the limit of the glob matcher in repo_query, which gives no
/// pattern for a longer one.
const GLOB_BYTES_MAX: u32 = 256;
pub const EDITS_MAX: usize = 256;
const TREE_DEPTH_MAX: usize = 512;
/// Maximum numbered source lines emitted in disk-sourced edit recovery context.
pub const RECOVERY_LINES_MAX: usize = 9;
/// Maximum UTF-8 byte budget for disk-sourced edit recovery context.
pub const RECOVERY_BYTES_MAX: usize = 2048;
/// Maximum numbered source lines emitted in F1 edit refusal disk windows.
pub const EDIT_RECOVERY_LINES_MAX: usize = 40;
/// Maximum UTF-8 byte budget for F1 edit refusal disk windows.
pub const EDIT_RECOVERY_BYTES_MAX: usize = 4096;

pub const DiskLineSpan = struct {
    first: u32 = 0,
    last: u32 = 0,
};

/// Bounded numbered disk-sourced source lines (single window or head+tail boundaries) for F1 edit
/// refusal recovery. Every emitted line carries a fresh `N#tag`.
pub const EditDiskWindow = struct {
    text: []const u8 = "",
    ranges: [2]DiskLineSpan = .{ .{}, .{} },
    range_count: usize = 0,
    total: u32 = 0,
    split_boundaries: bool = false,
    truncated: bool = false,
};

/// Bounded numbered disk-sourced source lines for edit failure recovery.
pub const DiskWindow = struct {
    text: []const u8 = "",
    first: u32 = 0,
    last: u32 = 0,
    total: u32 = 0,
    truncated: bool = false,
};
pub const EDIT_USAGE =
    "edit{path=\"a.zig\", lines={a,b}, replace=\"...\"} | " ++
    "edit{path=\"a.zig\", line=N, before|after=\"...\"} | " ++
    "edit{path=\"a.zig\", edits={{lines={a,b}, replace=\"...\"}, ...}} | " ++
    "edit{glob=\"src/**/*.zig\" or paths={...} or paths=r.qid, find=\"x\", with=\"y\", " ++
    "regex?, kinds?, expect?, dry?} | " ++
    "edit{glob=\"src/**/*.zig\" or paths={...} or paths=r.qid, " ++
    "steps={{find=..., with=..., regex?, kinds?}, " ++
    "{insert=..., after?|before?, last?, unless?}, {delete=...}}, expect?, dry?}";

/// The closed set of multi-file bulk `edit{}` execution modes.
pub const EditMode = enum {
    replace,
    steps,
};

/// Multi-file target selector: folders with glob pattern(s), explicit path list, or query `qid`
/// handle.
pub const TargetSpec = union(enum) {
    glob: struct { folders: []const []const u8, patterns: []const []const u8 },
    paths: []const []const u8,
    qid: []const u8,
};

pub const ReplacePlan = struct {
    target: TargetSpec,
    find: []const u8,
    repl: []const u8,
    is_regex: bool = false,
    top: u8 = 0,
    keep: ?[3]bool = null,
    expect: ?u32 = null,
    max_files: ?u32 = null,
    dry: bool = false,
    huge: bool = false,
};

pub const StepsPlan = struct {
    target: TargetSpec,
    steps: []const Step,
    expect: ?u32 = null,
    max_files: ?u32 = null,
    dry: bool = false,
    huge: bool = false,
};

/// Typed dispatch union covering multi-file bulk forms of `edit{}`.
pub const EditPlan = union(EditMode) {
    replace: ReplacePlan,
    steps: StepsPlan,
};

pub const FileEditCount = struct {
    path: []const u8,
    edits: u32,
};

/// Structured result returned by `edit{}` and serialized to `Outcome.details_json`.
pub const UnifiedEditResult = struct {
    ok: bool,
    mode: ?EditMode = null,
    files_changed: u32 = 0,
    edits_applied: u32 = 0,
    changed_paths: []const []const u8 = &.{},
    by_file: ?[]const FileEditCount = null,
    written: bool = false,
    text: []const u8 = "",
};
pub const WrittenFile = struct {
    path: []const u8,
    before_bytes: []const u8,
    after_bytes: []const u8,
    line_shifted: bool,
};

pub const EditOutcome = struct {
    outcome: Outcome,
    written_files: []const WrittenFile = &.{},
    /// What the edit left out, for a script that does not show the text; empty: nothing.
    note: []const u8 = "",
};

const ExecResult = struct {
    result: UnifiedEditResult,
    read_error: bool = false,
    written_files: []const WrittenFile = &.{},
    /// The huge files that the edit did not look into; empty: none.
    note: []const u8 = "",
};
const ParseResult = union(enum) {
    ok: EditPlan,
    err: []const u8,
};

// ---- Tree-sitter syntax kind classification

const NodeClass = enum {
    comment,
    string,
    interpolation,
    error_node,
    other,
};

const EXACT_NODE_CLASS = std.StaticStringMap(NodeClass).initComptime(.{
    .{ "ERROR", .error_node },
    .{ "character", .string },
    .{ "char_literal", .string },
    .{ "character_literal", .string },
    .{ "rune_literal", .string },
    .{ "interpolation", .interpolation },
    .{ "template_substitution", .interpolation },
    .{ "command_substitution", .interpolation },
    .{ "expansion", .interpolation },
    .{ "simple_expansion", .interpolation },
});

fn classify_node_type(node_type: []const u8) NodeClass {
    if (EXACT_NODE_CLASS.get(node_type)) |cls| return cls;
    if (std.mem.endsWith(u8, node_type, "_type")) return .other;
    if (std.mem.find(u8, node_type, "comment") != null) return .comment;
    if (std.mem.find(u8, node_type, "string") != null or
        std.mem.find(u8, node_type, "heredoc") != null) return .string;
    return .other;
}

/// Classifies byte offsets in a source file into `.code`, `.comment`, or `.string` using
/// Tree-sitter when a built-in grammar exists for `path`, falling back to line-based comment
/// and quote scanning otherwise (or inside Tree-sitter `ERROR` regions).
pub const SyntaxClassifier = struct {
    tree: ?*ts.Tree = null,
    fallback: file_helpers.Comment = .{},

    pub fn init(
        arena: Allocator,
        table: *const languages.Table,
        path: []const u8,
        source: []const u8,
    ) Allocator.Error!SyntaxClassifier {
        const fallback = try file_helpers.comment_of(arena, table, path);
        const tree = parse_tree(path, source);
        return .{ .tree = tree, .fallback = fallback };
    }

    pub fn deinit(self: *SyntaxClassifier) void {
        if (self.tree) |tree| {
            ts.ts_tree_delete(tree);
            self.tree = null;
        }
    }

    pub fn kind_at(self: *const SyntaxClassifier, source: []const u8, offset: usize) Kind {
        if (self.tree) |tree| {
            if (classify_in_tree(tree, offset)) |kind| return kind;
        }
        return file_helpers.kind_at(self.fallback, source, offset);
    }
};

pub fn has_builtin_grammar(path: []const u8) bool {
    const known = grammars.known_of_path(path) orelse return false;
    return switch (known) {
        .builtin => true,
        .download => false,
    };
}

pub const SyntaxErrorKind = enum {
    error_node,
    missing_token,
};

pub const SyntaxErrorInfo = struct {
    line: u32,
    column: u32,
    end_line: u32,
    kind: SyntaxErrorKind = .error_node,
    missing_token: []const u8 = "",
    before_errors: u32,
    after_errors: u32,
};

pub const SyntaxCheckResult = union(enum) {
    ok,
    introduced_error: SyntaxErrorInfo,
};

const SYNTAX_NODES_MAX: usize = 65_536;

const TreeErrorSummary = struct {
    count: u32 = 0,
    first_line: u32 = 0,
    first_col: u32 = 0,
    first_end_line: u32 = 0,
    first_kind: SyntaxErrorKind = .error_node,
    first_missing_token: []const u8 = "",
    near_line: u32 = 0,
    near_col: u32 = 0,
    near_end_line: u32 = 0,
    near_kind: SyntaxErrorKind = .error_node,
    near_missing_token: []const u8 = "",
};

fn count_tree_errors(tree: *const ts.Tree, focus_first: u32, focus_last: u32) TreeErrorSummary {
    var summary: TreeErrorSummary = .{};
    const root = ts.ts_tree_root_node(tree);
    if (ts.ts_node_is_null(root) or !ts.ts_node_has_error(root)) return summary;

    var cursor = ts.ts_tree_cursor_new(root);
    defer ts.ts_tree_cursor_delete(&cursor);

    var visited: usize = 0;
    var error_depth: usize = 0;
    var descending = true;
    while (visited < SYNTAX_NODES_MAX) : (visited += 1) {
        if (descending) {
            const node = ts.ts_tree_cursor_current_node(&cursor);
            if (!ts.ts_node_has_error(node)) {
                descending = false;
            } else if (ts.ts_node_is_error(node) or ts.ts_node_is_missing(node)) {
                const pt = ts.ts_node_start_point(node);
                const end_pt = ts.ts_node_end_point(node);
                const line = pt.row + 1;
                const col = pt.column + 1;
                const end_line = end_pt.row + 1;
                const is_missing = ts.ts_node_is_missing(node);
                const kind: SyntaxErrorKind = if (is_missing) .missing_token else .error_node;
                const tok: []const u8 = if (is_missing)
                    std.mem.span(ts.ts_node_type(node))
                else
                    "";
                if (error_depth == 0) {
                    summary.count += 1;
                    if (summary.first_line == 0) {
                        summary.first_line = line;
                        summary.first_col = col;
                        summary.first_end_line = end_line;
                        summary.first_kind = kind;
                        summary.first_missing_token = tok;
                    }
                }
                if (summary.near_line == 0 and line + 2 >= focus_first and line <= focus_last + 3) {
                    summary.near_line = line;
                    summary.near_col = col;
                    summary.near_end_line = end_line;
                    summary.near_kind = kind;
                    summary.near_missing_token = tok;
                }
                if (ts.ts_node_is_error(node) and
                    line + 2 < focus_first and
                    end_line >= focus_first and
                    ts.ts_tree_cursor_goto_first_child(&cursor))
                {
                    error_depth += 1;
                    continue;
                }
                descending = false;
            } else if (ts.ts_tree_cursor_goto_first_child(&cursor)) {
                continue;
            } else {
                descending = false;
            }
        }
        if (ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            descending = true;
        } else if (ts.ts_tree_cursor_goto_parent(&cursor)) {
            if (error_depth > 0 and ts.ts_node_is_error(ts.ts_tree_cursor_current_node(&cursor))) {
                error_depth -= 1;
            }
        } else {
            break;
        }
    }
    return summary;
}

/// Checks whether a positional edit introduced new Tree-sitter syntax errors (`ERROR` or
/// `MISSING` nodes) compared to `before_src`. Files without a built-in grammar return `.ok`.
pub fn check_syntax_regression(
    path: []const u8,
    before_src: []const u8,
    after_src: []const u8,
    focus_first: u32,
    focus_last: u32,
) SyntaxCheckResult {
    if (!has_builtin_grammar(path)) return .ok;
    const after_tree = parse_tree(path, after_src) orelse return .ok;
    defer ts.ts_tree_delete(after_tree);
    const after_root = ts.ts_tree_root_node(after_tree);
    if (ts.ts_node_is_null(after_root) or !ts.ts_node_has_error(after_root)) return .ok;

    const after_err = count_tree_errors(after_tree, focus_first, focus_last);
    if (after_err.count == 0) return .ok;

    const before_err: TreeErrorSummary = if (parse_tree(path, before_src)) |before_tree| blk: {
        defer ts.ts_tree_delete(before_tree);
        break :blk count_tree_errors(before_tree, focus_first, focus_last);
    } else .{};

    if (after_err.count <= before_err.count) return .ok;
    const spans_focus = after_err.first_line + 2 < focus_first and
        after_err.first_end_line >= focus_first;
    const use_near = after_err.near_line != 0;
    const err_line = if (use_near)
        after_err.near_line
    else if (spans_focus)
        focus_first
    else
        after_err.first_line;
    const err_col = if (use_near)
        after_err.near_col
    else if (spans_focus)
        1
    else
        after_err.first_col;
    const err_end_line = if (use_near)
        after_err.near_end_line
    else
        after_err.first_end_line;
    const err_kind = if (use_near) after_err.near_kind else after_err.first_kind;
    const err_tok = if (use_near)
        after_err.near_missing_token
    else
        after_err.first_missing_token;
    const final_line = if (err_line > 0) err_line else focus_first;
    return .{ .introduced_error = .{
        .line = final_line,
        .column = if (err_col > 0) err_col else 1,
        .end_line = if (err_end_line >= final_line) err_end_line else final_line,
        .kind = err_kind,
        .missing_token = err_tok,
        .before_errors = before_err.count,
        .after_errors = after_err.count,
    } };
}

fn parse_tree(path: []const u8, source: []const u8) ?*ts.Tree {
    if (source.len == 0 or source.len > std.math.maxInt(u32)) return null;
    const known = grammars.known_of_path(path) orelse return null;
    const builtin = switch (known) {
        .builtin => |b| b,
        .download => return null,
    };
    const grammar = grammars.builtin_grammar(builtin);
    const parser = ts.ts_parser_new() orelse return null;
    defer ts.ts_parser_delete(parser);
    if (!ts.ts_parser_set_language(parser, grammar.language)) return null;
    return ts.ts_parser_parse_string(parser, null, source.ptr, @intCast(source.len));
}

/// Reusable Tree-sitter syntax-kind classifier for a single source file (`code`/`comment`/`string`).
pub const TreeClassifier = struct {
    tree: ?*ts.Tree = null,

    pub fn init(path: []const u8, source: []const u8) TreeClassifier {
        return .{ .tree = parse_tree(path, source) };
    }

    pub fn deinit(self: *TreeClassifier) void {
        if (self.tree) |t| ts.ts_tree_delete(t);
        self.tree = null;
    }

    pub fn classify(self: *const TreeClassifier, offset: usize) ?Kind {
        const t = self.tree orelse return null;
        return classify_in_tree(t, offset);
    }
};
fn classify_in_tree(tree: *const ts.Tree, offset: usize) ?Kind {
    var node = ts.ts_tree_root_node(tree);
    if (ts.ts_node_is_null(node)) return null;
    if (offset < ts.ts_node_start_byte(node) or offset >= ts.ts_node_end_byte(node)) return null;
    var current: Kind = .code;
    for (0..TREE_DEPTH_MAX) |_| {
        switch (classify_node_type(ts.kind(node))) {
            .error_node => return null,
            .comment => return .comment,
            .string => current = .string,
            .interpolation => current = .code,
            .other => {},
        }
        const count = ts.ts_node_child_count(node);
        if (count == 0) break;
        var lo: u32 = 0;
        var hi: u32 = count;
        var next_node: ?ts.Node = null;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const child = ts.ts_node_child(node, mid);
            const start = ts.ts_node_start_byte(child);
            const end = ts.ts_node_end_byte(child);
            if (offset < start) {
                hi = mid;
            } else if (offset >= end) {
                lo = mid + 1;
            } else {
                next_node = child;
                break;
            }
        }
        node = next_node orelse break;
    }
    return current;
}

// ---- Argument parsing & strict enum validation

/// All canonical named fields accepted by single-file positional or multi-file bulk `edit{}`.
pub const REQUEST_FIELDS = surface.EDIT_REQUEST_FIELDS;

const TopField = enum {
    mode,
    path,
    glob,
    paths,
    qid,
    find,
    with,
    regex,
    kinds,
    steps,
    expect,
    max_files,
    dry,
    huge,
};

comptime {
    for (@typeInfo(TopField).@"enum".field_names) |name| {
        var found = false;
        for (REQUEST_FIELDS) |f| {
            if (std.mem.eql(u8, f, name)) {
                found = true;
                break;
            }
        }
        assert(found);
    }
}

const StepField = enum {
    find,
    with,
    regex,
    kinds,
    insert,
    after,
    before,
    last,
    unless,
    delete,
};

fn get(o: std.json.ObjectMap, key: []const u8) ?JsonValue {
    const v = o.get(key) orelse return null;
    return if (v == .null) null else v;
}

fn truthy(v: ?JsonValue) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .bool => |b| b,
        else => true,
    };
}

fn string_of(v: ?JsonValue) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn value_desc(arena: Allocator, v: JsonValue) Allocator.Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |i| arena.print("{d}", .{i}),
        .float => |f| arena.print("{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        .array => "list",
        .object => "table",
        .null => "nil",
        .number_string => |s| s,
    };
}

const OptU32 = union(enum) {
    none,
    ok: u32,
    err: []const u8,
};

fn parse_u32_opt(
    arena: Allocator,
    field_name: []const u8,
    v: ?JsonValue,
) Allocator.Error!OptU32 {
    const x = v orelse return .none;
    switch (x) {
        .integer => |i| {
            if (i < 0 or i > std.math.maxInt(u32)) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: {s} must be a non-negative integer, got {d}.\n" ++
                        "Next step: pass a non-negative integer for {s}.",
                    .{ field_name, i, field_name },
                ) };
            }
            return .{ .ok = @intCast(i) };
        },
        .float => |f| {
            if (!std.math.isFinite(f) or f < 0 or @floor(f) != f or
                f > @as(f64, @floatFromInt(std.math.maxInt(u32))))
            {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: {s} must be a non-negative integer, got {d}.\n" ++
                        "Next step: pass a non-negative integer for {s}.",
                    .{ field_name, f, field_name },
                ) };
            }
            return .{ .ok = @intFromFloat(f) };
        },
        else => return .{ .err = try arena.print(
            "Error: edit{{}}: {s} must be an integer, got {s}.\n" ++
                "Next step: pass a non-negative integer for {s}.",
            .{ field_name, try value_desc(arena, x), field_name },
        ) },
    }
}

fn parse_kinds(arena: Allocator, v: ?JsonValue) Allocator.Error!union(enum) {
    ok: ?[3]bool,
    err: []const u8,
} {
    const x = v orelse return .{ .ok = null };
    if (x != .array or x.array.items.len == 0) {
        return .{ .err = "Error: edit{}: kinds must be a non-empty list of \"code\", " ++
            "\"comment\", or \"string\".\n" ++
            "Next step: pass kinds={\"code\"} (or combine \"code\", \"comment\", \"string\")." };
    }
    var keep: [3]bool = .{ false, false, false };
    for (x.array.items) |item| {
        if (item != .string) {
            return .{ .err = try arena.print(
                "Error: edit{{}}: unknown kind \"{s}\".\n" ++
                    "Next step: use kinds={{\"code\"}}, {{\"comment\"}}, or {{\"string\"}}.",
                .{try value_desc(arena, item)},
            ) };
        }
        const kind = std.meta.stringToEnum(Kind, item.string) orelse {
            return .{ .err = try arena.print(
                "Error: edit{{}}: unknown kind \"{s}\".\n" ++
                    "Next step: use kinds={{\"code\"}}, {{\"comment\"}}, or {{\"string\"}}.",
                .{item.string},
            ) };
        };
        keep[@backingInt(kind)] = true;
    }
    return .{ .ok = keep };
}

fn has_target(o: std.json.ObjectMap) bool {
    return get(o, "path") != null or get(o, "glob") != null or get(o, "paths") != null or
        get(o, "qid") != null;
}

fn parse_target_spec(arena: Allocator, o: std.json.ObjectMap) Allocator.Error!union(enum) {
    ok: TargetSpec,
    err: []const u8,
} {
    const path_val = get(o, "path");
    const glob_val = get(o, "glob");
    const paths_val = get(o, "paths");
    const qid_val = get(o, "qid");
    const path_plus_glob = path_val != null and glob_val != null and paths_val == null and qid_val == null;
    const count = @as(u8, @intFromBool(path_val != null)) +
        @as(u8, @intFromBool(glob_val != null)) +
        @as(u8, @intFromBool(paths_val != null)) +
        @as(u8, @intFromBool(qid_val != null));
    if (count == 0) {
        return .{ .err = "Error: edit{}: missing target (path, glob, paths, or qid).\n" ++
            "Next step: pass path=\"src/a.zig\", glob=\"src/**/*.zig\", " ++
            "paths={\"src/a.zig\"}, or paths=r.qid." };
    }
    if (count > 1 and !path_plus_glob) {
        return .{ .err = "Error: edit{}: specify only one target (path, glob, paths, or qid).\n" ++
            "Next step: keep a single target field (or path + glob together)." };
    }
    if (path_val != null and !path_plus_glob) {
        const pv = path_val.?;
        switch (pv) {
            .string => |s| {
                if (s.len == 0) {
                    return .{ .err = "Error: edit{}: path must be a non-empty string.\n" ++
                        "Next step: pass a relative path inside the workspace, e.g. path=\"src/a.zig\"." };
                }
                const one = try arena.alloc([]const u8, 1);
                one[0] = s;
                return .{ .ok = .{ .paths = one } };
            },
            .array => |arr| {
                if (arr.items.len == 0) return .{ .ok = .{ .paths = &.{} } };
                var list: std.ArrayList([]const u8) = .empty;
                for (arr.items, 1..) |item, i| {
                    if (item != .string or item.string.len == 0) {
                        return .{ .err = try arena.print(
                            "Error: edit{{}}: path item {d} must be a non-empty string.",
                            .{i},
                        ) };
                    }
                    try list.append(arena, item.string);
                }
                return .{ .ok = .{ .paths = list.items } };
            },
            else => return .{ .err = "Error: edit{}: path must be a non-empty string or list of strings." },
        }
    }
    if (qid_val) |qv| {
        const s = string_of(qv) orelse "";
        if (s.len == 0) {
            return .{ .err = "Error: edit{}: qid must be a non-empty handle string.\n" ++
                "Next step: pass qid=r.qid from a prior grep{}, files{}, or symbols{} call." };
        }
        return .{ .ok = .{ .qid = s } };
    }
    if (glob_val) |gv| {
        var folders: std.ArrayList([]const u8) = .empty;
        const root: JsonValue = .{ .string = "." };
        const given = path_val orelse root;
        const items: []const JsonValue = if (given == .array) given.array.items else &.{given};
        for (items) |item| {
            const folder = string_of(item) orelse "";
            if (folder.len > 0) try folders.append(arena, folder);
        }
        if (folders.items.len == 0 or folders.items.len != items.len) {
            return .{ .err = "Error: edit{}: path beside glob must be a non-empty folder or a " ++
                "list of folders.\nNext step: pass path=\"src\", glob=\"*.zig\"." };
        }
        var patterns: std.ArrayList([]const u8) = .empty;
        const append_patterns = struct {
            fn add(
                a: Allocator,
                out: *std.ArrayList([]const u8),
                text: []const u8,
            ) Allocator.Error!void {
                var it: repo_query.GlobPatterns = .{ .rest = text };
                while (it.next()) |pattern| try out.append(a, pattern);
            }
        }.add;
        switch (gv) {
            .string => |s| {
                if (s.len == 0) {
                    return .{ .err = "Error: edit{}: glob pattern must not be empty.\n" ++
                        "Next step: pass a glob such as glob=\"src/**/*.zig\"." };
                }
                try append_patterns(arena, &patterns, s);
            },
            .array => |arr| {
                if (arr.items.len == 0) {
                    return .{
                        .err = "Error: edit{}: glob list must not be empty.\n" ++
                            "Next step: pass glob patterns, e.g. glob={\"src/**/*.zig\"}.",
                    };
                }
                for (arr.items, 1..) |item, i| {
                    if (item != .string or item.string.len == 0) {
                        return .{ .err = try arena.print(
                            "Error: edit{{}}: glob item {d} must be a non-empty string.\n" ++
                                "Next step: pass glob pattern strings such as \"src/**/*.zig\".",
                            .{i},
                        ) };
                    }
                    try append_patterns(arena, &patterns, item.string);
                }
            },
            else => {
                return .{ .err = "Error: edit{}: glob must be a string or list of strings.\n" ++
                    "Next step: pass glob=\"src/**/*.zig\" or glob={\"src/**/*.zig\"}." };
            },
        }
        // No pattern means every file to the scan.
        if (patterns.items.len == 0) {
            return .{ .err = "Error: edit{}: glob pattern must not be empty.\n" ++
                "Next step: pass a glob such as glob=\"src/**/*.zig\"." };
        }
        return .{ .ok = .{ .glob = .{
            .folders = folders.items,
            .patterns = patterns.items,
        } } };
    }
    const pv = paths_val.?;
    switch (pv) {
        .string => |s| {
            if (s.len == 0) {
                return .{ .err = "Error: edit{}: paths string (qid handle) must not be empty.\n" ++
                    "Next step: pass paths=r.qid or paths={\"src/a.zig\"}." };
            }
            return .{ .ok = .{ .qid = s } };
        },
        .array => |arr| {
            var list: std.ArrayList([]const u8) = .empty;
            for (arr.items, 1..) |item, i| {
                if (item != .string or item.string.len == 0) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: paths item {d} must be a non-empty path string, " ++
                            "got {s}.\nNext step: pass a list of file paths such as " ++
                            "paths={{\"src/a.zig\"}}.",
                        .{ i, try value_desc(arena, item) },
                    ) };
                }
                try list.append(arena, item.string);
            }
            return .{ .ok = .{ .paths = list.items } };
        },
        .object => |obj| {
            var list: std.ArrayList([]const u8) = .empty;
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (truthy(entry.value_ptr.*)) try list.append(arena, entry.key_ptr.*);
            }
            std.mem.sort([]const u8, list.items, {}, less_than);
            return .{ .ok = .{ .paths = list.items } };
        },
        else => return .{ .err = try arena.print(
            "Error: edit{{}}: paths must be a list of paths or a qid string, got {s}.\n" ++
                "Next step: pass paths={{\"src/a.zig\"}} or paths=r.qid.",
            .{try value_desc(arena, pv)},
        ) },
    }
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn parse_steps_list(arena: Allocator, v: JsonValue) Allocator.Error!union(enum) {
    ok: []const Step,
    err: []const u8,
} {
    if (v != .array or v.array.items.len == 0) {
        return .{ .err = "Error: edit{}: steps must be a non-empty list of step tables.\n" ++
            "Next step: pass steps={{find=..., with=...}, {insert=..., after=...}}." };
    }
    const items = v.array.items;
    const plan = try arena.alloc(Step, items.len);
    for (items, plan, 1..) |item, *step, n| {
        if (item != .object) {
            return .{ .err = try arena.print(
                "Error: edit{{}}: step {d} must be a table of fields.\n" ++
                    "Next step: pass {{find=..., with=...}}, {{insert=..., after=...}}, " ++
                    "or {{delete=...}}.",
                .{n},
            ) };
        }
        const s = item.object;
        for (s.keys()) |key| {
            if (std.meta.stringToEnum(StepField, key) == null) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: step {d} has unknown field \"{s}\".\n" ++
                        "Next step: use find/with/regex/kinds, insert/after/before/last/unless, " ++
                        "or delete.",
                    .{ n, key },
                ) };
            }
        }
        const find = get(s, "find");
        const insert = get(s, "insert");
        const delete = get(s, "delete");
        const forms = @as(u8, @intFromBool(find != null)) +
            @intFromBool(insert != null) +
            @intFromBool(delete != null);
        if (forms != 1) {
            return .{ .err = try arena.print(
                "Error: edit{{}}: step {d} must specify one of find, insert, or delete.\n" ++
                    "Next step: split combined operations into separate steps.",
                .{n},
            ) };
        }
        for (s.keys()) |key| {
            const sf = std.meta.stringToEnum(StepField, key).?;
            const allowed = if (find != null)
                switch (sf) {
                    .find, .with, .regex, .kinds => true,
                    else => false,
                }
            else if (delete != null)
                sf == .delete
            else switch (sf) {
                .insert, .after, .before, .last, .unless => true,
                else => false,
            };
            if (!allowed) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: step {d} field \"{s}\" is not valid for this step kind.\n" ++
                        "Next step: check fields for find (with, regex, kinds), " ++
                        "insert (after, before, last, unless), or delete.",
                    .{ n, key },
                ) };
            }
        }
        if (delete) |d| {
            const ds = string_of(d) orelse "";
            if (ds.len == 0) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: step {d} delete must be a non-empty regex string.\n" ++
                        "Next step: pass a line-matching regex in delete=\"^pattern\".",
                    .{n},
                ) };
            }
            step.* = .{ .delete = ds };
            continue;
        }
        if (find) |f| {
            const fs = string_of(f) orelse "";
            const with = string_of(get(s, "with"));
            if (fs.len == 0 or with == null) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: step {d} requires non-empty string find and string with.\n" ++
                        "Next step: pass {{find=\"...\", with=\"...\"}}.",
                    .{n},
                ) };
            }
            step.* = .{
                .find = fs,
                .repl = with.?,
                .is_regex = truthy(get(s, "regex")),
            };
            if (step.is_regex) {
                const refs = try file_helpers.dollar_refs(arena, with.?);
                if (refs.err.len > 0) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: step {d}: {s}. No file was written.\n" ++
                            "Next step: use $1..$9 (or $$ for a literal $) in with.",
                        .{ n, refs.err },
                    ) };
                }
                step.repl = refs.repl;
                step.top = refs.top;
            }
            step.keep = switch (try parse_kinds(arena, get(s, "kinds"))) {
                .ok => |k| k,
                .err => |msg| return .{ .err = msg },
            };
            continue;
        }
        const after = get(s, "after");
        const before = get(s, "before");
        const unless = get(s, "unless");
        const text = string_of(insert) orelse "";
        const invalid_insert = text.len == 0 or
            (after != null and before != null) or
            (after != null and after.? != .string) or
            (before != null and before.? != .string) or
            (unless != null and unless.? != .string);
        if (invalid_insert) {
            return .{ .err = try arena.print(
                "Error: edit{{}}: step {d} insert requires non-empty text, at most one of " ++
                    "after/before (regex string), and optional unless (regex string).\n" ++
                    "Next step: pass {{insert=\"...\", after=\"^anchor\"}}.",
                .{n},
            ) };
        }
        step.* = .{
            .insert = if (std.mem.endsWith(u8, text, "\n"))
                text
            else
                try std.mem.concat(arena, u8, &.{ text, "\n" }),
            .anchor = if (after) |a| a.string else if (before) |b| b.string else "",
            .before = before != null,
            .unless = if (unless) |u| u.string else "",
            .last = truthy(get(s, "last")),
        };
    }
    return .{ .ok = plan };
}

fn check_mode_fields(
    arena: Allocator,
    o: std.json.ObjectMap,
    mode: EditMode,
) Allocator.Error!?[]const u8 {
    for (o.keys()) |key| {
        const tf = std.meta.stringToEnum(TopField, key).?;
        const allowed = switch (mode) {
            .replace => switch (tf) {
                .mode, .path, .glob, .paths, .qid, .find => true,
                .with, .regex, .kinds, .expect, .max_files, .dry, .huge => true,
                else => false,
            },
            .steps => switch (tf) {
                .mode, .path, .glob, .paths, .qid, .steps, .expect, .max_files, .dry, .huge => true,
                else => false,
            },
        };
        if (!allowed) {
            return try arena.print(
                "Error: edit{{}}: field \"{s}\" is not valid in {s} mode.\n" ++
                    "Next step: remove \"{s}\" or switch mode. Usage: {s}",
                .{ key, @tagName(mode), key, EDIT_USAGE },
            );
        }
    }
    return null;
}

/// Parses and strictly validates JSON arguments into a typed `EditPlan`.
pub fn parse_plan(arena: Allocator, args: JsonValue) Allocator.Error!ParseResult {
    if (args != .object) {
        return .{ .err = "Error: edit{} expects a table of named arguments.\n" ++
            "Next step: " ++ EDIT_USAGE };
    }
    const o = args.object;
    for (o.keys()) |key| {
        if (std.meta.stringToEnum(TopField, key) == null) {
            return .{ .err = try arena.print(
                "Error: edit{{}}: unknown field \"{s}\".\nNext step: {s}",
                .{ key, EDIT_USAGE },
            ) };
        }
    }
    const explicit_mode: ?EditMode = if (get(o, "mode")) |mv| blk: {
        const ms = string_of(mv) orelse {
            return .{ .err = try arena.print(
                "Error: edit{{}}: unknown mode \"{s}\".\n" ++
                    "Next step: set mode to \"replace\" or \"steps\", or omit mode.",
                .{try value_desc(arena, mv)},
            ) };
        };
        break :blk std.meta.stringToEnum(EditMode, ms) orelse {
            return .{ .err = try arena.print(
                "Error: edit{{}}: unknown mode \"{s}\".\n" ++
                    "Next step: set mode to \"replace\" or \"steps\", or omit mode.",
                .{ms},
            ) };
        };
    } else null;

    const has_replace = get(o, "find") != null or get(o, "with") != null;
    const has_steps = get(o, "steps") != null;

    if (has_replace and has_steps) {
        return .{ .err = "Error: edit{}: cannot mix replace (find/with) and bulk steps in one " ++
            "call.\nNext step: choose one form: find/with or steps." };
    }
    const mode: EditMode = explicit_mode orelse if (has_steps)
        .steps
    else if (has_replace)
        .replace
    else {
        return .{ .err = "Error: edit{}: missing edit operation (lines/line, find/with, " ++
            "or steps).\nNext step: " ++ EDIT_USAGE };
    };

    if (try check_mode_fields(arena, o, mode)) |msg| return .{ .err = msg };
    const dry = truthy(get(o, "dry"));
    const huge = truthy(get(o, "huge"));

    switch (mode) {
        .replace => {
            // Without a target: the files that grep{} without a path searches.
            const target: TargetSpec = if (has_target(o))
                switch (try parse_target_spec(arena, o)) {
                    .ok => |t| t,
                    .err => |msg| return .{ .err = msg },
                }
            else
                .{ .paths = &.{"."} };
            const find = string_of(get(o, "find")) orelse "";
            const with = string_of(get(o, "with"));
            if (find.len == 0 or with == null) {
                return .{ .err = "Error: edit{}: replace mode requires non-empty string find " ++
                    "and string with.\n" ++
                    "Next step: pass find=\"...\", with=\"...\" with glob, paths, or path." };
            }
            const is_regex = truthy(get(o, "regex"));
            var refs: file_helpers.DollarRefs = .{ .repl = with.? };
            if (is_regex) {
                refs = try file_helpers.dollar_refs(arena, with.?);
                if (refs.err.len > 0) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: {s}. No file was written.\n" ++
                            "Next step: use $1..$9 (or $$ for a literal $) in with.",
                        .{refs.err},
                    ) };
                }
            }
            const keep = switch (try parse_kinds(arena, get(o, "kinds"))) {
                .ok => |k| k,
                .err => |msg| return .{ .err = msg },
            };
            const expect: ?u32 = switch (try parse_u32_opt(arena, "expect", get(o, "expect"))) {
                .none => null,
                .ok => |n| n,
                .err => |msg| return .{ .err = msg },
            };
            const max_files: ?u32 = switch (try parse_u32_opt(arena, "max_files", get(o, "max_files"))) {
                .none => null,
                .ok => |n| n,
                .err => |msg| return .{ .err = msg },
            };
            return .{ .ok = .{ .replace = .{
                .target = target,
                .find = find,
                .repl = refs.repl,
                .is_regex = is_regex,
                .top = refs.top,
                .keep = keep,
                .expect = expect,
                .max_files = max_files,
                .dry = dry,
                .huge = huge,
            } } };
        },
        .steps => {
            const target = switch (try parse_target_spec(arena, o)) {
                .ok => |t| t,
                .err => |msg| return .{ .err = msg },
            };
            const steps_val = get(o, "steps") orelse {
                return .{ .err = "Error: edit{}: steps mode requires a non-empty steps list.\n" ++
                    "Next step: pass steps={{find=..., with=...}, {insert=..., after=...}}." };
            };
            const steps = switch (try parse_steps_list(arena, steps_val)) {
                .ok => |s| s,
                .err => |msg| return .{ .err = msg },
            };
            const expect: ?u32 = switch (try parse_u32_opt(arena, "expect", get(o, "expect"))) {
                .none => null,
                .ok => |n| n,
                .err => |msg| return .{ .err = msg },
            };
            const max_files: ?u32 = switch (try parse_u32_opt(arena, "max_files", get(o, "max_files"))) {
                .none => null,
                .ok => |n| n,
                .err => |msg| return .{ .err = msg },
            };
            return .{ .ok = .{ .steps = .{
                .target = target,
                .steps = steps,
                .expect = expect,
                .max_files = max_files,
                .dry = dry,
                .huge = huge,
            } } };
        },
    }
}

// ---- Target resolution & confinement

const ResolvedTargets = union(enum) {
    ok: []const []const u8,
    err: []const u8,
};

fn normalize_path_key(path: []const u8) []const u8 {
    var key = path;
    while (std.mem.startsWith(u8, key, "./")) key = key[2..];
    return key;
}

/// The files a folder target stands for: those that grep{path=folder} searches.
/// The files of a scope. A scope of more files than the limit gives those that hold `literal`,
/// when each match needs it (empty: no such text).
fn list_scope(
    arena: Allocator,
    files: Files,
    folders: []const []const u8,
    globs: []const u8,
    literal: []const u8,
) Failure!file_helpers.Found {
    const limit = file_helpers.FILES_MAX;
    const found = try files.list(arena, folders, globs, limit);
    if (!found.truncated or literal.len == 0) return found;
    const list_with = files.vtable.list_with orelse return found;
    return list_with(files.context, arena, folders, globs, literal, limit);
}

/// `find` as a literal that one line of each changed file holds, else "".
fn scope_literal(find: []const u8, is_regex: bool) []const u8 {
    if (is_regex or std.mem.findAny(u8, find, "\r\n\x00") != null) return "";
    return find;
}

fn folder_targets(
    arena: Allocator,
    files: Files,
    folder: []const u8,
    literal: []const u8,
) Failure!ResolvedTargets {
    const found = try list_scope(arena, files, &.{folder}, "", literal);
    if (found.err.len > 0) {
        return .{ .err = try arena.print(
            "Error: edit{{}}: cannot list \"{s}\": {s}. No file was written.\n" ++
                "Next step: verify the target paths.",
            .{ folder, found.err },
        ) };
    }
    if (found.truncated) {
        return .{ .err = try arena.print(
            "Error: edit{{}}: folder \"{s}\" has over {d} files{s}. No file was written.\n" ++
                "Next step: pass a narrower folder or explicit paths={{...}}.",
            .{ folder, file_helpers.FILES_MAX, if (literal.len > 0) " with find=" else "" },
        ) };
    }
    return .{ .ok = found.paths };
}

fn resolve_targets(
    arena: Allocator,
    files: Files,
    spec: TargetSpec,
    literal: []const u8,
) Failure!ResolvedTargets {
    var raw: std.ArrayList([]const u8) = .empty;
    switch (spec) {
        .glob => |scope| {
            for (scope.folders) |folder| for (scope.patterns) |given| {
                const pattern = try repo_query.glob_pattern_in(arena, folder, given);
                const bytes = std.mem.cutPrefix(u8, pattern, "!") orelse pattern;
                if (bytes.len > GLOB_BYTES_MAX) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: a glob of {d} bytes (with its folder) is refused: the " ++
                            "limit is {d}. No file was written.\n" ++
                            "Next step: pass shorter patterns as a list glob={{...}}, or " ++
                            "explicit paths={{...}}.",
                        .{ bytes.len, GLOB_BYTES_MAX },
                    ) };
                }
                if (repo_query.glob_brace_error(pattern)) |why| {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: glob \"{s}\" is refused: {s}.\n" ++
                            "Next step: pass glob=\"src/{{a,b}}/*.zig\" or explicit paths={{...}}.",
                        .{ pattern, why },
                    ) };
                }
            };
            const globs = try std.mem.join(arena, ",", scope.patterns);
            const found = try list_scope(arena, files, scope.folders, globs, literal);
            if (found.err.len > 0) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: cannot list glob \"{s}\": {s}. No file was written.\n" ++
                        "Next step: check the glob pattern or pass explicit paths={{...}}.",
                    .{ globs, found.err },
                ) };
            }
            if (found.truncated) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: glob \"{s}\" matches over {d} files{s}. " ++
                        "No file was written.\n" ++
                        "Next step: narrow the glob pattern or pass explicit paths={{...}}.",
                    .{
                        globs,
                        file_helpers.FILES_MAX,
                        if (literal.len > 0) " with find=" else "",
                    },
                ) };
            }
            try raw.appendSlice(arena, found.paths);
        },
        .paths => |paths| try raw.appendSlice(arena, paths),
        .qid => |qid| {
            const lookup = try files.resolve_qid(arena, qid) orelse {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: qid handle \"{s}\" cannot be resolved in this session.\n" ++
                        "Next step: pass explicit paths={{\"src/a.zig\"}} or glob=\"...\".",
                    .{qid},
                ) };
            };
            switch (lookup) {
                .found => |paths| try raw.appendSlice(arena, paths),
                .unknown => {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: unknown or expired qid \"{s}\".\n" ++
                            "Next step: run grep{{}}, files{{}}, or symbols{{}} again for a fresh qid, or pass " ++
                            "paths={{...}}.",
                        .{qid},
                    ) };
                },
            }
        },
    }
    var seen: std.hash_map.String(void) = .empty;
    var dedup: std.ArrayList([]const u8) = .empty;
    for (raw.items) |path| {
        if (path.len == 0) {
            return .{ .err = "Error: edit{}: empty path in target list.\n" ++
                "Next step: pass non-empty relative paths inside the workspace." };
        }
        const key = normalize_path_key(path);
        const gop = try seen.getOrPut(arena, key);
        if (!gop.found_existing) try dedup.append(arena, path);
    }
    return .{ .ok = dedup.items };
}

// ---- Multi-file single-step replace execution
// ---- Bounded disk-sourced recovery context

fn utf8_prefix_len(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    return end;
}

/// Formats up to `RECOVERY_LINES_MAX` (9) numbered disk lines within `RECOVERY_BYTES_MAX` (2048)
/// UTF-8-safe bytes around `[focus_first, focus_last]` (1-based inclusive). Callers MUST pass
/// unmodified disk lines, never staged edit buffers.
pub fn format_disk_lines(
    arena: Allocator,
    path: []const u8,
    disk_lines: []const []const u8,
    focus_first: u32,
    focus_last: u32,
) Allocator.Error!DiskWindow {
    const total: u32 = @intCast(disk_lines.len);
    if (total == 0) return .{ .total = 0 };

    const clamped_first: u32 = @min(@max(focus_first, 1), total);
    const clamped_last: u32 = @min(@max(focus_last, clamped_first), total);
    const req_span: u32 = clamped_last - clamped_first + 1;
    var truncated = req_span > RECOVERY_LINES_MAX;

    var win_first: u32 = clamped_first;
    var win_last: u32 = clamped_last;
    if (req_span >= RECOVERY_LINES_MAX) {
        win_last = clamped_first + @as(u32, RECOVERY_LINES_MAX) - 1;
    } else {
        const extra: u32 = @as(u32, RECOVERY_LINES_MAX) - req_span;
        const want_before: u32 = extra / 2;
        const want_after: u32 = extra - want_before;
        const avail_before: u32 = clamped_first - 1;
        const avail_after: u32 = total - clamped_last;
        var before = @min(want_before, avail_before);
        var after = @min(want_after, avail_after);
        if (before < want_before) {
            after = @min(avail_after, after + (want_before - before));
        }
        if (after < want_after) {
            before = @min(avail_before, before + (want_after - after));
        }
        win_first = clamped_first - before;
        win_last = clamped_last + after;
    }

    // Measure worst-case header size for model_text.read so total bytes stay <= RECOVERY_BYTES_MAX.
    var hdr_probe: std.Io.Writer.Allocating = .init(arena);
    model_text.read(&hdr_probe.writer, path, win_first, total, &.{""}) catch
        return error.OutOfMemory;
    const probe_row_len = std.fmt.count("  {d}#00\t\n", .{win_first});
    const header_overhead = hdr_probe.written().len -| probe_row_len + 16;

    // If expanded leading context would crowd out the focus line, trim leading context first.
    var raw_sum: usize = header_overhead;
    var li: u32 = win_first;
    while (li <= win_last) : (li += 1) {
        raw_sum += std.fmt.count("  {d}#00\t\n", .{li}) + disk_lines[li - 1].len;
    }
    while (raw_sum > RECOVERY_BYTES_MAX and win_first < clamped_first) {
        raw_sum -|= std.fmt.count("  {d}#00\t\n", .{win_first}) + disk_lines[win_first - 1].len;
        win_first += 1;
    }

    var bounded: [RECOVERY_LINES_MAX][]const u8 = undefined;
    var bounded_tags: [RECOVERY_LINES_MAX][2]u8 = undefined;
    var shown_count: usize = 0;
    var used_body: usize = 0;
    const body_budget = RECOVERY_BYTES_MAX -| header_overhead;

    var cur: u32 = win_first;
    while (cur <= win_last and shown_count < RECOVERY_LINES_MAX) : (cur += 1) {
        const line_raw = disk_lines[cur - 1];
        const row_fixed = std.fmt.count("  {d}#00\t\n", .{cur});
        if (used_body + row_fixed >= body_budget) {
            break;
        }
        bounded_tags[shown_count] = model_text.line_tag(line_raw);
        const avail = body_budget - used_body - row_fixed;
        if (line_raw.len <= avail) {
            bounded[shown_count] = line_raw;
            used_body += row_fixed + line_raw.len;
            shown_count += 1;
        } else {
            const cut_max = if (avail > 3) avail - 3 else avail;
            const cut = utf8_prefix_len(line_raw, cut_max);
            const clipped = if (avail > 3)
                try std.mem.concat(arena, u8, &.{ line_raw[0..cut], "..." })
            else
                line_raw[0..cut];
            bounded[shown_count] = clipped;
            used_body += row_fixed + clipped.len;
            shown_count += 1;
            truncated = true;
            break;
        }
    }
    if (shown_count == 0) return .{ .total = total, .truncated = true };
    const shown_last: u32 = win_first + @as(u32, @intCast(shown_count)) - 1;
    if (shown_last < clamped_last) truncated = true;

    var out: std.Io.Writer.Allocating = .init(arena);
    model_text.read_tagged(
        &out.writer,
        path,
        win_first,
        total,
        bounded[0..shown_count],
        bounded_tags[0..shown_count],
    ) catch
        return error.OutOfMemory;
    return .{
        .text = out.written(),
        .first = win_first,
        .last = shown_last,
        .total = total,
        .truncated = truncated,
    };
}

/// Splits unmodified disk bytes into lines (stripping `\r` from `\r\n`) and formats a bounded
/// numbered recovery window via `format_disk_lines`. Never pass staged edit output here.
pub fn format_disk_context(
    arena: Allocator,
    path: []const u8,
    disk_content: []const u8,
    focus_first: u32,
    focus_last: u32,
) Allocator.Error!DiskWindow {
    if (disk_content.len == 0) return .{ .total = 0 };
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < disk_content.len) : (i += 1) {
        if (disk_content[i] == '\n') {
            var end = i;
            if (end > start and disk_content[end - 1] == '\r') end -= 1;
            try lines.append(arena, disk_content[start..end]);
            start = i + 1;
        }
    }
    if (start < disk_content.len) {
        var end = disk_content.len;
        if (end > start and disk_content[end - 1] == '\r') end -= 1;
        try lines.append(arena, disk_content[start..end]);
    }
    return format_disk_lines(arena, path, lines.items, focus_first, focus_last);
}
/// Formats an F1 edit refusal disk window around `[focus_first, focus_last]` (1-based inclusive)
/// with fresh `N#tag` on every line. Up to `EDIT_RECOVERY_LINES_MAX` (40) lines and
/// `EDIT_RECOVERY_BYTES_MAX` (4096) bytes are shown in full; larger ranges emit head + tail
/// boundaries so the closing boundary is never truncated.
pub fn format_edit_disk_window(
    arena: Allocator,
    path: []const u8,
    disk_lines: []const []const u8,
    focus_first: u32,
    focus_last: u32,
) Allocator.Error!EditDiskWindow {
    const total: u32 = @intCast(disk_lines.len);
    if (total == 0) return .{ .total = 0 };

    const clamped_first: u32 = @min(@max(focus_first, 1), total);
    const clamped_last: u32 = @min(@max(focus_last, clamped_first), total);
    const win_first: u32 = if (clamped_first > 2) clamped_first - 2 else 1;
    const win_last: u32 = @min(total, clamped_last + 2);
    const win_span: usize = @intCast(win_last - win_first + 1);

    if (win_span <= EDIT_RECOVERY_LINES_MAX) {
        var hdr_probe: std.Io.Writer.Allocating = .init(arena);
        model_text.read(&hdr_probe.writer, path, win_first, total, &.{""}) catch
            return error.OutOfMemory;
        const probe_row_len = std.fmt.count("  {d}#00\t\n", .{win_first});
        const header_overhead = hdr_probe.written().len -| probe_row_len + 16;

        var raw_sum: usize = header_overhead;
        var li: u32 = win_first;
        while (li <= win_last) : (li += 1) {
            const cleaned = std.mem.trimEnd(u8, disk_lines[li - 1], "\r");
            raw_sum += std.fmt.count("  {d}#00\t\n", .{li}) + @min(cleaned.len, 240);
        }
        if (raw_sum <= EDIT_RECOVERY_BYTES_MAX) {
            var bounded: [EDIT_RECOVERY_LINES_MAX][]const u8 = undefined;
            var bounded_tags: [EDIT_RECOVERY_LINES_MAX][2]u8 = undefined;
            var shown_count: usize = 0;
            var used_body: usize = 0;
            const body_budget = EDIT_RECOVERY_BYTES_MAX -| header_overhead;
            var fit_all = true;

            var cur: u32 = win_first;
            while (cur <= win_last and shown_count < EDIT_RECOVERY_LINES_MAX) : (cur += 1) {
                const raw_line = std.mem.trimEnd(u8, disk_lines[cur - 1], "\r");
                const row_fixed = std.fmt.count("  {d}#00\t\n", .{cur});
                if (used_body + row_fixed >= body_budget) {
                    fit_all = false;
                    break;
                }
                bounded_tags[shown_count] = model_text.line_tag(raw_line);
                const avail = @min(body_budget - used_body - row_fixed, 240);
                if (raw_line.len <= avail) {
                    bounded[shown_count] = raw_line;
                    used_body += row_fixed + raw_line.len;
                } else {
                    const cut_max = if (avail > 3) avail - 3 else avail;
                    const cut = utf8_prefix_len(raw_line, cut_max);
                    const clipped = if (avail > 3)
                        try std.mem.concat(arena, u8, &.{ raw_line[0..cut], "..." })
                    else
                        raw_line[0..cut];
                    bounded[shown_count] = clipped;
                    used_body += row_fixed + clipped.len;
                }
                shown_count += 1;
            }
            if (fit_all and shown_count == win_span) {
                var out: std.Io.Writer.Allocating = .init(arena);
                model_text.read_tagged(
                    &out.writer,
                    path,
                    win_first,
                    total,
                    bounded[0..shown_count],
                    bounded_tags[0..shown_count],
                ) catch return error.OutOfMemory;
                var res: EditDiskWindow = .{
                    .text = out.written(),
                    .total = total,
                    .range_count = 1,
                };
                res.ranges[0] = .{ .first = win_first, .last = win_last };
                return res;
            }
        }
    }

    // Large edit (>40 lines or >4096 bytes): emit head boundary + omitted count + tail boundary.
    const head_first: u32 = if (clamped_first > 1) clamped_first - 1 else 1;
    const head_last: u32 = @min(total, clamped_first + 2);
    const tail_first_raw: u32 = if (clamped_last > 2) clamped_last - 2 else 1;
    const tail_first: u32 = @max(head_last + 1, tail_first_raw);
    const tail_last: u32 = @min(total, clamped_last + 1);

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const max_line_bytes: usize = 200;
    try write_tagged_disk_slice(arena, w, disk_lines, head_first, head_last, max_line_bytes);
    var res: EditDiskWindow = .{
        .total = total,
        .split_boundaries = true,
        .truncated = true,
    };
    res.ranges[0] = .{ .first = head_first, .last = head_last };
    res.range_count = 1;
    if (tail_first <= tail_last) {
        const omitted: u32 = tail_first - head_last - 1;
        if (omitted > 0) {
            w.print("  ... ({d} lines omitted) ...\n", .{omitted}) catch
                return error.OutOfMemory;
        }
        try write_tagged_disk_slice(arena, w, disk_lines, tail_first, tail_last, max_line_bytes);
        if (omitted == 0) {
            res.ranges[0].last = tail_last;
            res.split_boundaries = false;
        } else {
            res.ranges[1] = .{ .first = tail_first, .last = tail_last };
            res.range_count = 2;
        }
    }
    res.text = out.written();
    return res;
}

fn write_tagged_disk_slice(
    arena: Allocator,
    w: *std.Io.Writer,
    disk_lines: []const []const u8,
    first: u32,
    last: u32,
    max_line_bytes: usize,
) Allocator.Error!void {
    _ = arena;
    var ln = first;
    while (ln <= last) : (ln += 1) {
        const raw_line = std.mem.trimEnd(u8, disk_lines[ln - 1], "\r");
        const tag = model_text.line_tag(raw_line);
        if (raw_line.len <= max_line_bytes) {
            w.print("  {d}#{s}\t{s}\n", .{ ln, &tag, raw_line }) catch return error.OutOfMemory;
        } else {
            const cut_max = if (max_line_bytes > 3) max_line_bytes - 3 else max_line_bytes;
            const cut = utf8_prefix_len(raw_line, cut_max);
            w.print("  {d}#{s}\t{s}...\n", .{ ln, &tag, raw_line[0..cut] }) catch
                return error.OutOfMemory;
        }
    }
}

/// Formats ~5 simulated lines (`info.line - 2 .. info.line + 2`) WITHOUT `#tag` (so simulated
/// line numbers are never confused with disk `N#tag`) plus a column-aligned caret under
/// `info.line`.
pub fn format_simulated_syntax_error(
    arena: Allocator,
    simulated: []const u8,
    info: SyntaxErrorInfo,
) Allocator.Error![]const u8 {
    if (simulated.len == 0) return "";
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < simulated.len) : (i += 1) {
        if (simulated[i] == '\n') {
            var end = i;
            if (end > start and simulated[end - 1] == '\r') end -= 1;
            try lines.append(arena, simulated[start..end]);
            start = i + 1;
        }
    }
    if (start < simulated.len) {
        var end = simulated.len;
        if (end > start and simulated[end - 1] == '\r') end -= 1;
        try lines.append(arena, simulated[start..end]);
    }
    const total: u32 = @intCast(lines.items.len);
    if (total == 0) return "";

    const err_line: u32 = @min(@max(info.line, 1), total);
    const win_first: u32 = if (err_line > 2) err_line - 2 else 1;
    const win_last: u32 = @min(total, err_line + 2);
    const max_line_bytes: usize = 200;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    var ln = win_first;
    while (ln <= win_last) : (ln += 1) {
        const raw_line = lines.items[ln - 1];
        const clipped_len = if (raw_line.len <= max_line_bytes)
            raw_line.len
        else
            utf8_prefix_len(raw_line, max_line_bytes - 3);
        const clipped = raw_line[0..clipped_len];
        if (raw_line.len <= max_line_bytes) {
            w.print("  {d}\t{s}\n", .{ ln, clipped }) catch return error.OutOfMemory;
        } else {
            w.print("  {d}\t{s}...\n", .{ ln, clipped }) catch return error.OutOfMemory;
        }
        if (ln == err_line) {
            const num_width = std.fmt.count("  {d}", .{ln});
            var pad_i: usize = 0;
            while (pad_i < num_width) : (pad_i += 1) {
                w.writeByte(' ') catch return error.OutOfMemory;
            }
            w.writeByte('\t') catch return error.OutOfMemory;
            const col_zero: usize = if (info.column > 0) info.column - 1 else 0;
            const caret_off: usize = @min(col_zero, clipped.len);
            var ci: usize = 0;
            while (ci < caret_off) : (ci += 1) {
                const ch: u8 = if (clipped[ci] == '\t') '\t' else ' ';
                w.writeByte(ch) catch return error.OutOfMemory;
            }
            switch (info.kind) {
                .missing_token => {
                    if (info.missing_token.len > 0) {
                        w.print("^ MISSING \"{s}\"\n", .{info.missing_token}) catch
                            return error.OutOfMemory;
                    } else {
                        w.writeAll("^ MISSING\n") catch return error.OutOfMemory;
                    }
                },
                .error_node => {
                    w.writeAll("^ ERROR\n") catch return error.OutOfMemory;
                },
            }
        }
    }
    return out.written();
}

// ---- Single-step multi-file replace execution

const ReplaceFile = struct {
    path: []const u8,
    count: u32,
    line: u32,
    preview: []const u8,
    disk_content: []const u8,
};

fn format_miss_context(
    arena: Allocator,
    path: []const u8,
    original: []const u8,
    find: []const u8,
    repl: []const u8,
    number: usize,
) Allocator.Error![]const u8 {
    const exact_span = edit_match.exact_indent_span(original, find);
    const msg = try edit_match.missing(arena, original, find, repl, number, path, path, .{
        .exact_span = exact_span,
        .offer_retry = false,
    });
    return std.mem.concat(arena, u8, &.{ msg, "\n" });
}

/// Why a file that the call names cannot be edited; null for a file that a query found.
const LINE_BY_LINE = "a regex sees one line at a time in the {d} huge files";

fn binary_refusal(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return arena.print(
        "Error: edit{{}}: \"{s}\" is a binary file. No file was written.\n" ++
            "Next step: remove it from the target.",
        .{path},
    );
}

fn refused_named(
    arena: Allocator,
    files: Files,
    path: []const u8,
    read: file_helpers.Read,
) Allocator.Error!?[]const u8 {
    if (files.searched) return null;
    if (read.binary) return try binary_refusal(arena, path);
    if (read.content.len > file_helpers.EDIT_BYTES_MAX) return try arena.print(
        "Error: edit{{}}: \"{s}\" is {d} bytes, over the {d} MiB of an edit. No file was " ++
            "written.\nNext step: remove it from the target.",
        .{ path, read.content.len, file_helpers.EDIT_BYTES_MAX >> 20 },
    );
    return null;
}

/// The names for one error line: the first SHOWN, then the count of the others.
fn file_names(arena: Allocator, paths: []const []const u8) Allocator.Error![]const u8 {
    const shown = paths[0..@min(paths.len, file_helpers.SHOWN)];
    const names = try std.mem.join(arena, ", ", shown);
    if (shown.len == paths.len) return names;
    return arena.print("{s} and {d} more", .{ names, paths.len - shown.len });
}

const LeftOut = struct { path: []const u8, bytes: u64 };

const HugeTarget = union(enum) {
    /// Not named and no huge=true: it is in the note of the result.
    left_out,
    binary,
    /// The whole refusal.
    err: []const u8,
    scan: file_helpers.HugeScan,
};

/// The matches of a huge file, or why there are none. A file that the call names is refused
/// without huge=true, with the count; one that a folder, a glob or a qid finds is left out.
fn scan_huge(
    arena: Allocator,
    files: Files,
    path: []const u8,
    bytes: u64,
    is_named: bool,
    allowed: bool,
    steps: []const huge_edit.Step,
    crlf_steps: bool,
) Failure!HugeTarget {
    if (!is_named and !allowed) return .left_out;
    const size = try huge_file.size_text(arena, bytes);
    for (steps) |step| {
        const pattern = if (step.delete.len > 0) step.delete else if (step.regex) step.find else "";
        if (huge_edit.regex_names_line_break(pattern)) return .{ .err = try arena.print(
            "Error: edit{{}}: \"{s}\" is {s}: a regex sees one line of a huge file at a time, " ++
                "and \"{s}\" names a line break. No file was written.\n" ++
                "Next step: use a literal find (no regex=true): it can span lines.",
            .{ path, size, pattern },
        ) };
    }
    const scan = try files.vtable.scan_huge.?(files.context, arena, path, steps, crlf_steps);
    if (scan.binary) return .binary;
    if (scan.err.len > 0) return .{ .err = try arena.print(
        "Error: edit{{}}: {s}. No file was written.",
        .{scan.err},
    ) };
    if (allowed) return .{ .scan = scan };
    var total: u64 = 0;
    for (scan.report.counts) |count| total += count;
    return .{ .err = try arena.print(
        "Error: edit{{}}: \"{s}\" is {s}, over the {d} MiB of a normal edit; it has {d} " ++
            "matches. No file was written.\n" ++
            "Next step: make the same call with huge=true.",
        .{ path, size, huge_file.NORMAL_BYTES_MAX >> 20, total },
    ) };
}

/// The line of a result that names the huge files with no edit; "": none.
fn left_out_note(arena: Allocator, left_out: []LeftOut) Allocator.Error![]const u8 {
    if (left_out.len == 0) return "";
    std.mem.sort(LeftOut, left_out, {}, struct {
        fn larger(_: void, a: LeftOut, b: LeftOut) bool {
            return a.bytes > b.bytes;
        }
    }.larger);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "not searched, not edited: {d} huge files (", .{left_out.len});
    const shown = left_out[0..@min(left_out.len, 3)];
    for (shown, 0..) |file, i| {
        const size = try huge_file.size_text(arena, file.bytes);
        try out.print(arena, "{s}{s} {s}", .{ if (i > 0) ", " else "", file.path, size });
    }
    if (left_out.len > shown.len) {
        try out.print(arena, " and {d} more", .{left_out.len - shown.len});
    }
    try out.appendSlice(arena, "); huge=true edits them too");
    return out.items;
}

fn exec_replace(arena: Allocator, files: Files, plan: ReplacePlan) Failure!ExecResult {
    var targets: std.ArrayList([]const u8) = .empty;
    const literal = scope_literal(plan.find, plan.is_regex);
    var left_out: std.ArrayList(LeftOut) = .empty;
    var huge_count: u32 = 0;
    switch (try resolve_targets(arena, files, plan.target, literal)) {
        .ok => |paths| try targets.appendSlice(arena, paths),
        .err => |msg| return .{ .result = .{ .ok = false, .mode = .replace, .text = msg } },
    }
    var known: std.hash_map.String(void) = .empty;
    for (targets.items) |path| try known.put(arena, normalize_path_key(path), {});
    // An image that the call names itself is refused; one that a folder or a glob finds is
    // left out. A file that the call names must have a match; a folder's files need none.
    const named_count = if (plan.target == .paths) targets.items.len else 0;
    var unmatched: std.ArrayList([]const u8) = .empty;
    const table = try languages.merge(arena, &.{});
    var changed: std.ArrayList(ReplaceFile) = .empty;
    var contents: std.ArrayList(file_helpers.NewContent) = .empty;
    var skipped: [3]u32 = .{ 0, 0, 0 };
    var total: u32 = 0;
    var first_disk_path: []const u8 = "";
    var first_disk_content: []const u8 = "";

    var index: usize = 0;
    while (index < targets.items.len) : (index += 1) {
        const path = targets.items[index];
        const read = try files.read(arena, path);
        if (index < named_count) {
            if (try refused_named(arena, files, path, read)) |why| {
                return .{ .result = .{ .ok = false, .mode = .replace, .text = why } };
            }
        }
        if (read.binary or (read.image and index >= named_count)) continue;
        if (read.folder) {
            switch (try folder_targets(arena, files, path, literal)) {
                .ok => |paths| for (paths) |file| {
                    const entry = try known.getOrPut(arena, normalize_path_key(file));
                    if (!entry.found_existing) try targets.append(arena, file);
                },
                .err => |msg| return .{ .result = .{ .ok = false, .mode = .replace, .text = msg } },
            }
            continue;
        }
        if (read.huge_bytes > 0) {
            const is_named = index < named_count;
            if (plan.keep != null and (is_named or plan.huge)) {
                return .{ .result = .{ .ok = false, .mode = .replace, .text = try arena.print(
                    "Error: edit{{}}: kinds= needs the whole syntax, and \"{s}\" is too large " ++
                        "for it. No file was written.\nNext step: make the call without kinds=.",
                    .{path},
                ) } };
            }
            const steps = try arena.dupe(huge_edit.Step, &.{
                .{ .find = plan.find, .with = plan.repl, .regex = plan.is_regex },
            });
            const bytes = read.huge_bytes;
            const scan = switch (try scan_huge(
                arena,
                files,
                path,
                bytes,
                is_named,
                plan.huge,
                steps,
                false,
            )) {
                .left_out => {
                    try left_out.append(arena, .{ .path = path, .bytes = bytes });
                    continue;
                },
                .binary => if (is_named and !files.searched) return .{ .result = .{
                    .ok = false,
                    .mode = .replace,
                    .text = try binary_refusal(arena, path),
                } } else continue,
                .err => |msg| return .{ .result = .{ .ok = false, .mode = .replace, .text = msg } },
                .scan => |scan| scan,
            };
            const count = scan.report.counts[0];
            if (count == 0) {
                if (!is_named or files.searched) continue;
                const has_new = literal.len > 0 and plan.repl.len > 0 and blk: {
                    const again = try files.vtable.scan_huge.?(
                        files.context,
                        arena,
                        path,
                        &.{.{ .find = plan.repl, .with = plan.repl }},
                        false,
                    );
                    break :blk again.err.len == 0 and again.report.counts[0] > 0;
                };
                if (!has_new) try unmatched.append(arena, path);
                continue;
            }
            huge_count += 1;
            try changed.append(arena, .{
                .path = path,
                .count = count,
                .line = scan.report.line,
                .preview = scan.report.preview,
                .disk_content = "",
            });
            if (!plan.dry) try contents.append(arena, .{ .huge = scan.request });
            total +|= count;
            continue;
        }
        if (read.err.len > 0) {
            return .{
                .read_error = true,
                .result = .{
                    .ok = false,
                    .mode = .replace,
                    .text = try arena.print(
                        "Error: edit{{}}: cannot read \"{s}\": {s}. No file was written.\n" ++
                            "Next step: verify the target paths.",
                        .{ path, read.err },
                    ),
                },
            };
        }
        if (first_disk_path.len == 0) {
            first_disk_path = path;
            first_disk_content = read.content;
        }
        var classifier: ?SyntaxClassifier = null;
        if (plan.keep != null) {
            classifier = try SyntaxClassifier.init(arena, &table, path, read.content);
        }
        defer if (classifier) |*cls| cls.deinit();

        const comment = if (classifier) |cls| cls.fallback else file_helpers.Comment{};
        const cls_ptr: ?*const SyntaxClassifier = if (classifier) |*cls| cls else null;
        const res = try file_helpers.replace_text_classified(
            arena,
            comment,
            cls_ptr,
            read.content,
            plan.find,
            plan.repl,
            plan.is_regex,
            plan.top,
            plan.keep,
            &skipped,
        );
        if (res.err.len > 0) {
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .text = try arena.print(
                    "Error: edit{{}}: {s}. No file was written.\n" ++
                        "Next step: fix the find/with pattern and retry.",
                    .{res.err},
                ),
            } };
        }
        if (res.count == 0) {
            // The new text is there already: the edit was made before, so a repeat is no failure.
            const done = !plan.is_regex and plan.repl.len > 0 and
                std.mem.find(u8, read.content, plan.repl) != null;
            if (index < named_count and !files.searched and !done) {
                try unmatched.append(arena, path);
            }
            continue;
        }
        const shown = file_helpers.preview_of(read.content, res.first);
        try changed.append(arena, .{
            .path = path,
            .count = res.count,
            .line = shown.line,
            .preview = shown.text,
            .disk_content = if (!plan.dry or changed.items.len == 0) read.content else "",
        });
        if (!plan.dry) try contents.append(arena, .{ .text = res.out });
        total += res.count;
    }

    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "{d} replacements in {d} files", .{ total, changed.items.len });
    if (plan.keep != null) try file_helpers.skipped_line(&w, arena, skipped);
    for (changed.items[0..@min(changed.items.len, file_helpers.SHOWN)]) |f| {
        try w.print(arena, "\n{s}: {d} (line {d}: {s})", .{ f.path, f.count, f.line, f.preview });
    }

    if (huge_count > 0 and plan.is_regex) {
        try w.print(arena, "\n" ++ LINE_BY_LINE, .{huge_count});
    }
    const note = try left_out_note(arena, left_out.items);
    if (note.len > 0) try w.print(arena, "\n{s}", .{note});

    if (plan.max_files) |limit_files| {
        if (changed.items.len > limit_files) {
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .files_changed = @intCast(changed.items.len),
                .edits_applied = total,
                .text = try arena.print(
                    "Error: edit{{}}: {d} files would change, exceeding max_files={d}. No file was written.\n{s}",
                    .{ changed.items.len, limit_files, w.items },
                ),
            } };
        }
    }
    if (plan.expect) |want| {
        if (want != total) {
            const ctx_text: []const u8 = if (changed.items.len > 0 and
                changed.items[0].disk_content.len == 0)
                ""
            else if (changed.items.len > 0)
                (try format_disk_context(
                    arena,
                    changed.items[0].path,
                    changed.items[0].disk_content,
                    changed.items[0].line,
                    changed.items[0].line,
                )).text
            else if (targets.items.len == 1 and first_disk_content.len > 0)
                if (!plan.is_regex and plan.find.len > 0)
                    try format_miss_context(
                        arena,
                        first_disk_path,
                        first_disk_content,
                        plan.find,
                        plan.repl,
                        1,
                    )
                else
                    (try format_disk_context(arena, first_disk_path, first_disk_content, 1, 1)).text
            else
                "";
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .text = try arena.print(
                    "Error: edit{{}}: expected {d} replacements, found {s}\n" ++
                        "No file was written.\n{s}" ++
                        "Next step: inspect the matches above and " ++
                        "adjust the pattern, target scope, or expect count.",
                    .{ want, w.items, ctx_text },
                ),
            } };
        }
    } else if (total == 0 and targets.items.len == 1 and first_disk_content.len > 0 and
        !plan.is_regex and plan.find.len > 0)
    {
        const miss_ctx = try format_miss_context(
            arena,
            first_disk_path,
            first_disk_content,
            plan.find,
            plan.repl,
            1,
        );
        try w.append(arena, '\n');
        try w.appendSlice(arena, std.mem.trimEnd(u8, miss_ctx, "\n"));
    }
    if (plan.expect == null and unmatched.items.len > 0) {
        return .{ .result = .{
            .ok = false,
            .mode = .replace,
            .text = try arena.print(
                "Error: edit{{}}: find= has no match in {s}. No file was written.\n{s}\n" ++
                    "Next step: edit by position with the N#tag lines of a read{{}}, or pass " ++
                    "expect=0 if no match is a valid result.",
                .{ try file_names(arena, unmatched.items), w.items },
            ),
        } };
    }
    const changed_paths = try arena.alloc([]const u8, changed.items.len);
    for (changed.items, changed_paths) |f, *out_path| out_path.* = f.path;

    if (!plan.dry and changed_paths.len > 0) {
        const why = try files.claim_batch(arena, changed_paths);
        if (why.len > 0) {
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .text = try arena.print(
                    "Error: edit{{}}: claim refused: {s}. No file was written.\n" ++
                        "Next step: claim or release conflicting paths before retrying.",
                    .{why},
                ),
            } };
        }
        if (try file_helpers.write_all(
            arena,
            files,
            "edit",
            changed_paths,
            contents.items,
        )) |refused| {
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .text = try arena.print(
                    "Error: {s}\nNext step: check file permissions and inspect partially " ++
                        "written paths if any.",
                    .{refused.text},
                ),
            } };
        }
    }

    var written_files: []WrittenFile = &.{};
    if (!plan.dry and changed_paths.len > 0) {
        const pattern_shifts = if (plan.is_regex)
            regex_can_shift_lines(plan.find, plan.repl)
        else
            std.mem.count(u8, plan.find, "\n") != std.mem.count(u8, plan.repl, "\n");
        written_files = try arena.alloc(WrittenFile, changed.items.len);
        for (changed.items, contents.items, written_files) |f, content, *wf| {
            const after_bytes = if (content == .text) content.text else "";
            const shifted = pattern_shifts or content == .huge or
                std.mem.count(u8, f.disk_content, "\n") != std.mem.count(u8, after_bytes, "\n");
            wf.* = .{
                .path = f.path,
                .before_bytes = f.disk_content,
                .after_bytes = after_bytes,
                .line_shifted = shifted,
            };
        }
    }

    const text = if (plan.dry)
        try std.mem.concat(arena, u8, &.{ "dry run: ", w.items })
    else
        w.items;
    const by_file = try arena.alloc(FileEditCount, changed.items.len);
    for (changed.items, by_file) |f, *out_f| out_f.* = .{ .path = f.path, .edits = f.count };
    return .{
        .result = .{
            .ok = true,
            .mode = .replace,
            .files_changed = @intCast(changed_paths.len),
            .edits_applied = total,
            .changed_paths = changed_paths,
            .by_file = by_file,
            .written = !plan.dry and changed_paths.len > 0,
            .text = text,
        },
        .written_files = written_files,
        .note = note,
    };
}

// ---- Multi-step bulk refactor execution

const StepFile = struct {
    path: []const u8,
    replaced: u32,
    inserted: u32,
    deleted: u32,
    line: u32,
    preview: []const u8,
    disk_content: []const u8,
    line_shifted: bool,
};
fn regex_can_shift_lines(find: []const u8, repl: []const u8) bool {
    if (std.mem.findAny(u8, repl, "\n\r") != null) return true;
    if (std.mem.findAny(u8, find, "\n\r") != null) return true;
    const multiline_tokens = [_][]const u8{
        "\\n", "\\r", "\\s", "\\x0a", "\\x0d", "[^", "[[:space:]]", "(?",
    };
    for (multiline_tokens) |tok| {
        if (std.mem.find(u8, find, tok) != null) return true;
    }
    return false;
}

fn exec_steps(arena: Allocator, files: Files, plan: StepsPlan) Failure!ExecResult {
    // Only one find step makes its text a must for each changed file.
    const literal = if (plan.steps.len == 1 and plan.steps[0].find.len > 0)
        scope_literal(plan.steps[0].find, plan.steps[0].is_regex)
    else
        "";
    const targets = switch (try resolve_targets(arena, files, plan.target, literal)) {
        .ok => |paths| paths,
        .err => |msg| return .{ .result = .{ .ok = false, .mode = .steps, .text = msg } },
    };

    var has_find = false;
    var has_filter = false;
    for (plan.steps) |step| {
        if (step.find.len > 0) has_find = true;
        if (step.keep != null) has_filter = true;
    }

    const table = try languages.merge(arena, &.{});
    const counts = try arena.alloc(u32, plan.steps.len);
    @memset(counts, 0);
    const per = try arena.alloc(u32, plan.steps.len);
    // A step is met by a change, or by its insert text that is in a file already.
    const met = try arena.alloc(bool, plan.steps.len);
    @memset(met, false);
    var unmatched: std.ArrayList([]const u8) = .empty;

    var changed: std.ArrayList(StepFile) = .empty;
    var contents: std.ArrayList(file_helpers.NewContent) = .empty;
    var writes: std.ArrayList(bool) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var present: std.ArrayList([]const u8) = .empty;
    var left_out: std.ArrayList(LeftOut) = .empty;
    var huge_count: u32 = 0;
    const huge_steps = try arena.alloc(huge_edit.Step, plan.steps.len);
    var has_regex = false;
    // The first step that a huge file cannot take.
    var whole_step: ?usize = null;
    for (plan.steps, huge_steps, 0..) |step, *huge_step, i| {
        huge_step.* = .{
            .find = step.find,
            .with = step.repl,
            .regex = step.is_regex,
            .delete = step.delete,
        };
        if (step.is_regex or step.delete.len > 0) has_regex = true;
        if (whole_step == null and (step.insert.len > 0 or step.keep != null)) whole_step = i;
    }
    var skipped: [3]u32 = .{ 0, 0, 0 };
    var total_replaced: u32 = 0;
    var read_count: u32 = 0;
    var first_disk_path: []const u8 = "";
    var first_disk_content: []const u8 = "";
    var first_missing_path: []const u8 = "";
    var first_missing_disk: []const u8 = "";
    for (targets) |path| {
        const read = try files.read(arena, path);
        if (plan.target == .paths) {
            if (try refused_named(arena, files, path, read)) |why| {
                return .{ .result = .{ .ok = false, .mode = .steps, .text = why } };
            }
        }
        if (read.binary or (read.image and plan.target != .paths)) continue;
        if (read.huge_bytes > 0) {
            const is_named = plan.target == .paths;
            const bytes = read.huge_bytes;
            if (whole_step) |i| if (is_named or plan.huge) {
                const is_insert = plan.steps[i].insert.len > 0;
                return .{ .result = .{ .ok = false, .mode = .steps, .text = try arena.print(
                    "Error: edit{{}}: step {d}: {s} needs the whole text, and \"{s}\" is too " ++
                        "large for it. No file was written.\nNext step: {s}",
                    .{
                        i + 1,
                        if (is_insert) "insert=" else "kinds=",
                        path,
                        if (is_insert)
                            "use find= with the anchor text, and with= with that text and the " ++
                                "new lines."
                        else
                            "make the call without kinds=.",
                    },
                ) } };
            };
            const scan = switch (try scan_huge(
                arena,
                files,
                path,
                bytes,
                is_named,
                plan.huge,
                huge_steps,
                true,
            )) {
                .left_out => {
                    try left_out.append(arena, .{ .path = path, .bytes = bytes });
                    continue;
                },
                .binary => if (is_named and !files.searched) return .{ .result = .{
                    .ok = false,
                    .mode = .steps,
                    .text = try binary_refusal(arena, path),
                } } else continue,
                .err => |msg| return .{ .result = .{ .ok = false, .mode = .steps, .text = msg } },
                .scan => |scan| scan,
            };
            read_count += 1;
            var replaced: u32 = 0;
            var deleted: u32 = 0;
            for (scan.report.counts, plan.steps, counts, met) |n, step, *count, *step_met| {
                count.* +|= n;
                if (n > 0) step_met.* = true;
                if (step.delete.len > 0) deleted +|= n else replaced +|= n;
            }
            if (replaced == 0 and deleted == 0) {
                try unmatched.append(arena, path);
                continue;
            }
            huge_count += 1;
            try changed.append(arena, .{
                .path = path,
                .replaced = replaced,
                .inserted = 0,
                .deleted = deleted,
                .line = scan.report.line,
                .preview = scan.report.preview,
                .disk_content = "",
                .line_shifted = true,
            });
            if (!plan.dry) {
                try contents.append(arena, .{ .huge = scan.request });
                try writes.append(arena, true);
            }
            total_replaced +|= replaced;
            continue;
        }
        if (read.err.len > 0) {
            return .{
                .read_error = true,
                .result = .{
                    .ok = false,
                    .mode = .steps,
                    .text = try arena.print(
                        "Error: edit{{}}: cannot read \"{s}\": {s}. No file was written.\n" ++
                            "Next step: verify the target paths.",
                        .{ path, read.err },
                    ),
                },
            };
        }
        read_count += 1;
        const original = read.content;
        if (first_disk_path.len == 0) {
            first_disk_path = path;
            first_disk_content = original;
        }
        const crlf = std.mem.find(u8, original, "\r\n") != null;
        var s = if (crlf)
            try std.mem.replaceOwned(u8, arena, original, "\r\n", "\n")
        else
            original;

        var replaced: u32 = 0;
        var inserted: u32 = 0;
        var deleted: u32 = 0;
        var had = false;
        var step_shifted = false;
        var inserts: std.ArrayList(Insert) = .empty;
        @memset(per, 0);
        for (plan.steps, 0..) |step, i| {
            if (step.find.len > 0) {
                var classifier: ?SyntaxClassifier = null;
                if (step.keep != null) {
                    classifier = try SyntaxClassifier.init(arena, &table, path, s);
                }
                defer if (classifier) |*cls| cls.deinit();

                const comment = if (classifier) |cls| cls.fallback else file_helpers.Comment{};
                const cls_ptr: ?*const SyntaxClassifier = if (classifier) |*cls| cls else null;
                const res = try file_helpers.replace_text_classified(
                    arena,
                    comment,
                    cls_ptr,
                    s,
                    step.find,
                    step.repl,
                    step.is_regex,
                    step.top,
                    step.keep,
                    &skipped,
                );
                if (res.err.len > 0) {
                    return .{ .result = .{
                        .ok = false,
                        .mode = .steps,
                        .text = try arena.print(
                            "Error: edit{{}}: step {d}: {s}. No file was written.\n" ++
                                "Next step: fix the pattern in step {d} and retry.",
                            .{ i + 1, res.err, i + 1 },
                        ),
                    } };
                }
                if (res.count > 0) {
                    const nl_diff = std.mem.count(u8, step.find, "\n") !=
                        std.mem.count(u8, step.repl, "\n");
                    if ((step.is_regex and regex_can_shift_lines(step.find, step.repl)) or
                        (!step.is_regex and nl_diff))
                    {
                        step_shifted = true;
                    }
                    s = res.out;
                    replaced += res.count;
                    per[i] += res.count;
                }
                continue;
            }
            if (step.delete.len > 0) {
                const res = try file_helpers.delete_lines(arena, s, step.delete);
                if (res.err.len > 0) {
                    return .{ .result = .{
                        .ok = false,
                        .mode = .steps,
                        .text = try arena.print(
                            "Error: edit{{}}: step {d} delete: {s}. No file was written.\n" ++
                                "Next step: fix the delete regex in step {d} and retry.",
                            .{ i + 1, res.err, i + 1 },
                        ),
                    } };
                }
                s = res.out;
                deleted += res.n;
                per[i] += res.n;
                continue;
            }
            if (has_find and replaced == 0) continue;
            const entry = for (inserts.items) |*item| {
                if (std.mem.eql(u8, item.text, step.insert)) break item;
            } else blk: {
                try inserts.append(arena, .{ .text = step.insert });
                break :blk &inserts.items[inserts.items.len - 1];
            };
            if (entry.placed or entry.there) continue;
            var there = false;
            if (step.unless.len > 0) {
                const res = try file_helpers.line_find(arena, s, step.unless, false);
                if (res.err.len > 0) {
                    return .{ .result = .{
                        .ok = false,
                        .mode = .steps,
                        .text = try arena.print(
                            "Error: edit{{}}: step {d} unless: {s}. No file was written.\n" ++
                                "Next step: fix the unless regex in step {d} and retry.",
                            .{ i + 1, res.err, i + 1 },
                        ),
                    } };
                }
                there = res.found;
            } else {
                there = try file_helpers.has_line(arena, s, step.insert);
            }
            if (there) {
                entry.there = true;
                if (inserted == 0) had = true;
                continue;
            }
            var at: usize = 0;
            var text = step.insert;
            if (step.anchor.len > 0) {
                const res = try file_helpers.line_find(arena, s, step.anchor, step.last);
                if (res.err.len > 0) {
                    return .{ .result = .{
                        .ok = false,
                        .mode = .steps,
                        .text = try arena.print(
                            "Error: edit{{}}: step {d} anchor: {s}. No file was written.\n" ++
                                "Next step: fix the after/before regex in step {d} and retry.",
                            .{ i + 1, res.err, i + 1 },
                        ),
                    } };
                }
                if (!res.found) {
                    entry.lost = true;
                    continue;
                }
                at = if (std.mem.findScalarLast(u8, s[0..res.at], '\n')) |nl| nl + 1 else 0;
                if (!step.before) {
                    at = file_helpers.statement_end(s, at) orelse {
                        entry.lost = true;
                        continue;
                    };
                    if (at == s.len and s.len > 0 and s[s.len - 1] != '\n') {
                        text = try std.mem.concat(arena, u8, &.{ "\n", text });
                    }
                }
            }
            s = try std.mem.concat(arena, u8, &.{ s[0..at], text, s[at..] });
            inserted += 1;
            per[i] += 1;
            entry.placed = true;
        }

        const lost = for (inserts.items) |item| {
            if (item.lost and !item.placed and !item.there) break true;
        } else false;
        if (lost) {
            if (first_missing_path.len == 0) {
                first_missing_path = path;
                first_missing_disk = original;
            }
            try missing.append(arena, path);
            try unmatched.append(arena, path);
            continue;
        }
        if (had) try present.append(arena, path);
        for (per, counts) |n, *count| count.* += n;
        var touched = false;
        for (plan.steps, per, met) |step, n, *step_met| {
            const there = for (inserts.items) |item| {
                if (std.mem.eql(u8, item.text, step.insert)) break item.there or item.placed;
            } else false;
            if (n == 0 and !there) continue;
            step_met.* = true;
            touched = true;
        }
        if (!touched) try unmatched.append(arena, path);
        if (crlf) s = try std.mem.replaceOwned(u8, arena, s, "\n", "\r\n");
        if (std.mem.eql(u8, s, original) and replaced == 0) continue;

        var diff_at: usize = 0;
        while (diff_at < s.len and diff_at < original.len and s[diff_at] == original[diff_at]) {
            diff_at += 1;
        }
        const shown = file_helpers.preview_of(original, @min(diff_at, original.len));
        const file_shifted = step_shifted or inserted > 0 or deleted > 0 or
            std.mem.count(u8, original, "\n") != std.mem.count(u8, s, "\n");
        try changed.append(arena, .{
            .path = path,
            .replaced = replaced,
            .inserted = inserted,
            .deleted = deleted,
            .line = shown.line,
            .preview = shown.text,
            .disk_content = if (!plan.dry or changed.items.len == 0) original else "",
            .line_shifted = file_shifted,
        });
        if (!plan.dry) {
            try contents.append(arena, .{ .text = s });
            try writes.append(arena, !std.mem.eql(u8, s, original));
        }
        total_replaced += replaced;
    }

    var inserted_all: u32 = 0;
    var deleted_all: u32 = 0;
    for (changed.items) |f| {
        inserted_all += f.inserted;
        deleted_all += f.deleted;
    }
    const edits_applied = total_replaced + inserted_all + deleted_all;
    var w: std.ArrayList(u8) = .empty;
    try w.print(
        arena,
        "{d} replacements, {d} inserts and {d} deleted lines in {d} files",
        .{ total_replaced, inserted_all, deleted_all, changed.items.len },
    );
    for (counts, plan.steps, 1..) |n, step, i| {
        if (n > 0) continue;
        var what: []const u8 = "find";
        var label = step.find;
        if (step.insert.len > 0) {
            what = "insert";
            label = std.mem.trimEnd(u8, step.insert, "\n");
        } else if (step.delete.len > 0) {
            what = "delete";
            label = step.delete;
        }
        if (label.len > file_helpers.PREVIEW / 2) label = label[0 .. file_helpers.PREVIEW / 2];
        try w.print(
            arena,
            "\nstep {d} ({s} \"{s}\"): 0 changes in {d} files",
            .{ i, what, label, read_count },
        );
    }
    if (has_filter and skipped[0] + skipped[1] + skipped[2] > 0) {
        try file_helpers.skipped_line(&w, arena, skipped);
    }
    try file_helpers.paths_line(&w, arena, "no anchor (file not changed)", missing.items);
    if (huge_count > 0 and has_regex) try w.print(arena, "\n" ++ LINE_BY_LINE, .{huge_count});
    const note = try left_out_note(arena, left_out.items);
    if (note.len > 0) try w.print(arena, "\n{s}", .{note});
    try file_helpers.paths_line(&w, arena, "insert already there", present.items);
    for (changed.items[0..@min(changed.items.len, file_helpers.SHOWN)]) |f| {
        try w.print(
            arena,
            "\n{s}: {d} replaced, {d} inserted, {d} deleted (line {d}: {s})",
            .{ f.path, f.replaced, f.inserted, f.deleted, f.line, f.preview },
        );
    }

    var first_missed_find: ?usize = null;
    for (counts, plan.steps, 0..) |n, step, idx| {
        if (n == 0 and step.find.len > 0 and !step.is_regex) {
            first_missed_find = idx;
            break;
        }
    }

    if (plan.max_files) |limit_files| {
        if (changed.items.len > limit_files) {
            return .{ .result = .{
                .ok = false,
                .mode = .steps,
                .files_changed = @intCast(changed.items.len),
                .edits_applied = edits_applied,
                .text = try arena.print(
                    "Error: edit{{}}: {d} files would change, exceeding max_files={d}. No file was written.\n{s}",
                    .{ changed.items.len, limit_files, w.items },
                ),
            } };
        }
    }
    if (plan.expect) |want| {
        const actual = if (has_find) total_replaced else edits_applied;
        if (want != actual) {
            const ctx_text: []const u8 = if (first_missing_disk.len > 0)
                (try format_disk_context(arena, first_missing_path, first_missing_disk, 1, 1)).text
            else if (changed.items.len > 0 and changed.items[0].disk_content.len == 0)
                ""
            else if (changed.items.len > 0) blk: {
                const disk_ctx = try format_disk_context(
                    arena,
                    changed.items[0].path,
                    changed.items[0].disk_content,
                    changed.items[0].line,
                    changed.items[0].line,
                );
                if (targets.len == 1 and first_disk_content.len > 0) {
                    if (first_missed_find) |miss_idx| {
                        const miss_step = plan.steps[miss_idx];
                        const miss_ctx = try format_miss_context(
                            arena,
                            first_disk_path,
                            first_disk_content,
                            miss_step.find,
                            miss_step.repl,
                            miss_idx + 1,
                        );
                        break :blk try std.mem.concat(arena, u8, &.{ disk_ctx.text, miss_ctx });
                    }
                }
                break :blk disk_ctx.text;
            } else if (targets.len == 1 and first_disk_content.len > 0)
                if (first_missed_find) |miss_idx|
                    try format_miss_context(
                        arena,
                        first_disk_path,
                        first_disk_content,
                        plan.steps[miss_idx].find,
                        plan.steps[miss_idx].repl,
                        miss_idx + 1,
                    )
                else
                    (try format_disk_context(arena, first_disk_path, first_disk_content, 1, 1)).text
            else
                "";
            return .{ .result = .{
                .ok = false,
                .mode = .steps,
                .text = try arena.print(
                    "Error: edit{{}}: expected {d} changes, found {s}\nNo file was written.\n{s}" ++
                        "Next step: inspect the step counts above and adjust the steps, target " ++
                        "scope, or expect count.",
                    .{ want, w.items, ctx_text },
                ),
            } };
        }
    } else if (targets.len == 1 and first_disk_content.len > 0) {
        if (first_missed_find) |miss_idx| {
            const miss_step = plan.steps[miss_idx];
            const miss_ctx = try format_miss_context(
                arena,
                first_disk_path,
                first_disk_content,
                miss_step.find,
                miss_step.repl,
                miss_idx + 1,
            );
            try w.append(arena, '\n');
            try w.appendSlice(arena, std.mem.trimEnd(u8, miss_ctx, "\n"));
        }
    }
    const none_expected = plan.expect != null and plan.expect.? == 0;
    if (!none_expected) {
        if (std.mem.findScalar(bool, met, false)) |i| {
            return .{ .result = .{
                .ok = false,
                .mode = .steps,
                .text = try arena.print(
                    "Error: edit{{}}: step {d} has 0 matches. No step was written.\n{s}\n" ++
                        "Next step: correct or remove step {d}, or pass expect=0 if no match " ++
                        "is a valid result.",
                    .{ i + 1, w.items, i + 1 },
                ),
            } };
        }
    }
    if (plan.expect == null and plan.target == .paths and !files.searched and
        unmatched.items.len > 0)
    {
        return .{ .result = .{
            .ok = false,
            .mode = .steps,
            .text = try arena.print(
                "Error: edit{{}}: no step has a match in {s}. No step was written.\n{s}\n" ++
                    "Next step: correct the steps or remove the file from the target.",
                .{ try file_names(arena, unmatched.items), w.items },
            ),
        } };
    }

    var write_names: std.ArrayList([]const u8) = .empty;
    var write_texts: std.ArrayList(file_helpers.NewContent) = .empty;
    if (!plan.dry) {
        for (changed.items, contents.items, writes.items) |f, content, do_write| {
            if (!do_write) continue;
            try write_names.append(arena, f.path);
            try write_texts.append(arena, content);
        }
    }
    if (!plan.dry and write_names.items.len > 0) {
        const why = try files.claim_batch(arena, write_names.items);
        if (why.len > 0) {
            return .{ .result = .{
                .ok = false,
                .mode = .steps,
                .text = try arena.print(
                    "Error: edit{{}}: claim refused: {s}. No file was written.\n" ++
                        "Next step: claim or release conflicting paths before retrying.",
                    .{why},
                ),
            } };
        }
        if (try file_helpers.write_all(
            arena,
            files,
            "edit",
            write_names.items,
            write_texts.items,
        )) |refused| {
            return .{ .result = .{
                .ok = false,
                .mode = .steps,
                .text = try arena.print(
                    "Error: {s}\nNext step: check file permissions and inspect partially " ++
                        "written paths if any.",
                    .{refused.text},
                ),
            } };
        }
    }

    var written_files: []WrittenFile = &.{};
    if (!plan.dry and write_names.items.len > 0) {
        var wf_list: std.ArrayList(WrittenFile) = .empty;
        for (changed.items, contents.items, writes.items) |f, content, do_write| {
            if (!do_write) continue;
            try wf_list.append(arena, .{
                .path = f.path,
                .before_bytes = f.disk_content,
                .after_bytes = if (content == .text) content.text else "",
                .line_shifted = f.line_shifted,
            });
        }
        written_files = wf_list.items;
    }

    const changed_paths = try arena.alloc([]const u8, changed.items.len);
    for (changed.items, changed_paths) |f, *out_path| out_path.* = f.path;

    const text = if (plan.dry)
        try std.mem.concat(arena, u8, &.{ "dry run: ", w.items })
    else
        w.items;
    const by_file = try arena.alloc(FileEditCount, changed.items.len);
    for (changed.items, by_file) |f, *out_f| {
        out_f.* = .{ .path = f.path, .edits = f.replaced + f.inserted + f.deleted };
    }
    return .{
        .result = .{
            .ok = true,
            .mode = .steps,
            .files_changed = @intCast(changed_paths.len),
            .edits_applied = edits_applied,
            .changed_paths = changed_paths,
            .by_file = by_file,
            .written = !plan.dry and write_names.items.len > 0,
            .text = text,
        },
        .written_files = written_files,
        .note = note,
    };
}

// ---- Public entry points

fn exec_args(arena: Allocator, files: Files, args: JsonValue) Failure!ExecResult {
    const plan = switch (try parse_plan(arena, args)) {
        .ok => |p| p,
        .err => |msg| return .{ .result = .{ .ok = false, .text = msg } },
    };
    return switch (plan) {
        .replace => |p| exec_replace(arena, files, p),
        .steps => |p| exec_steps(arena, files, p),
    };
}

/// Typed Zig entry point returning `UnifiedEditResult`.
pub fn edit_structured(
    arena: Allocator,
    files: Files,
    args: JsonValue,
) Failure!UnifiedEditResult {
    return (try exec_args(arena, files, args)).result;
}

/// Unified `edit{...}` helper entry point compatible with codemode's `file_helper` runner.
/// Returns `Outcome` with `details_json` encoding `UnifiedEditResult`:
/// `{ok, mode, files_changed, edits_applied, changed_paths, written, text}`.
pub fn edit_with_writes(arena: Allocator, files: Files, args: JsonValue) Failure!EditOutcome {
    const exec = try exec_args(arena, files, args);
    const details = try std.json.Stringify.valueAlloc(
        arena,
        exec.result,
        .{ .emit_null_optional_fields = false },
    );
    return .{
        .outcome = .{
            .failed = !exec.result.ok,
            .read_error = exec.read_error,
            .text = exec.result.text,
            .details_json = details,
        },
        .written_files = exec.written_files,
        .note = exec.note,
    };
}

pub fn edit(arena: Allocator, files: Files, args: JsonValue) Failure!Outcome {
    return (try edit_with_writes(arena, files, args)).outcome;
}

const testing = std.testing;

const MockFiles = struct {
    entries: []const Entry,
    write_calls: usize = 0,

    const Entry = struct {
        path: []const u8,
        content: []const u8,
    };

    fn as_files(self: *MockFiles) Files {
        return .{
            .context = self,
            .vtable = &.{
                .read = mock_read,
                .list = mock_list,
                .resolve_qid = mock_resolve_qid,
                .write = mock_write,
            },
        };
    }

    fn mock_read(ctx: *anyopaque, _: Allocator, path: []const u8) Failure!file_helpers.Read {
        const self: *MockFiles = @ptrCast(@alignCast(ctx));
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.path, path)) return .{ .content = e.content };
        }
        for (self.entries) |e| {
            if (std.mem.startsWith(u8, e.path, path) and e.path[path.len] == '/')
                return .{ .err = "is a folder, not a file", .folder = true };
        }
        return .{ .err = "not found" };
    }
    fn mock_list(
        ctx: *anyopaque,
        arena: Allocator,
        folders: []const []const u8,
        globs: []const u8,
        _: u32,
    ) Failure!file_helpers.Found {
        const self: *MockFiles = @ptrCast(@alignCast(ctx));
        const scoped = try repo_query.scope_glob(arena, folders, globs);
        var paths: std.ArrayList([]const u8) = .empty;
        for (self.entries) |e| {
            if (globs.len > 0 and !repo_query.glob_match(scoped, e.path)) continue;
            for (folders) |folder| {
                const rest = std.mem.cutPrefix(u8, e.path, folder) orelse "";
                const inside = std.mem.startsWith(u8, rest, "/");
                if (!inside and !std.mem.eql(u8, folder, ".")) continue;
                try paths.append(arena, e.path);
                break;
            }
        }
        return .{ .paths = paths.items };
    }

    /// Each handle holds the path of its name.
    fn mock_resolve_qid(
        _: *anyopaque,
        arena: Allocator,
        qid: []const u8,
    ) Failure!file_helpers.QidLookup {
        return .{ .found = try arena.dupe([]const u8, &.{qid}) };
    }

    fn mock_write(
        ctx: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
    ) Failure![]const u8 {
        const self: *MockFiles = @ptrCast(@alignCast(ctx));
        self.write_calls += 1;
        return "";
    }
};

test "unified_edit: replace and steps surface edit_match near-match diagnostics on miss" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\// header line 1
        \\// header line 2
        \\// header line 3
        \\// header line 4
        \\// header line 5
        \\// header line 6
        \\// header line 7
        \\// header line 8
        \\pub fn compute(a: u32, b: u32) u32 {
        \\    const total = a + b;
        \\    return total;
        \\}
        \\
    ;
    var mock: MockFiles = .{ .entries = &.{.{ .path = "src/calc.zig", .content = body }} };
    const f = mock.as_files();

    // Expect failure on single-file replace surfaces indentation-ignored near match, not line 1.
    // Expect failure on single-file replace surfaces indentation-ignored near match, not line 1.
    const rep_json =
        "{\"path\":\"src/calc.zig\",\"find\":\"        const total = a + b;\"," ++
        "\"with\":\"    const sum = a + b;\",\"expect\":1}";
    const rep_args = try std.json.parseFromSliceLeaky(JsonValue, arena, rep_json, .{});
    const rep_res = try edit_structured(arena, f, rep_args);
    try testing.expect(!rep_res.ok);
    try testing.expect(std.mem.find(u8, rep_res.text, "old not found in src/calc.zig") != null);
    try testing.expect(std.mem.find(u8, rep_res.text, "const total = a + b;") != null);
    try testing.expect(std.mem.find(u8, rep_res.text, "10") != null);

    // A miss in one named file is a failure also without expect.
    const rep_miss_json =
        "{\"path\":\"src/calc.zig\",\"find\":\"        const total = a + b;\"," ++
        "\"with\":\"    const sum = a + b;\"}";
    const rep_miss_args = try std.json.parseFromSliceLeaky(JsonValue, arena, rep_miss_json, .{});
    const rep_miss = try edit_structured(arena, f, rep_miss_args);
    try testing.expect(!rep_miss.ok);
    try testing.expectEqual(@as(u32, 0), rep_miss.edits_applied);
    try testing.expect(std.mem.find(u8, rep_miss.text, "old not found in src/calc.zig") != null);
    // The new text is in the file already: the edit was made before, so a repeat is no failure.
    const again_json =
        "{\"path\":\"src/calc.zig\",\"find\":\"const sum = a + b;\"," ++
        "\"with\":\"const total = a + b;\"}";
    const again_args = try std.json.parseFromSliceLeaky(JsonValue, arena, again_json, .{});
    const again = try edit_structured(arena, f, again_args);
    try testing.expect(again.ok);
    // Each file of a list must have a match too; the rows of a query need none.
    const list_json =
        "{\"paths\":[\"src/calc.zig\"],\"find\":\"no_such_text\",\"with\":\"other\"}";
    const list_args = try std.json.parseFromSliceLeaky(JsonValue, arena, list_json, .{});
    try testing.expect(!(try edit_structured(arena, f, list_args)).ok);
    var rows = f;
    rows.searched = true;
    try testing.expect((try edit_structured(arena, rows, list_args)).ok);
    // One step with no match stops all steps.
    const dead_json =
        "{\"path\":\"src/calc.zig\",\"steps\":[{\"find\":\"total\",\"with\":\"sum\"}," ++
        "{\"find\":\"no_such_text\",\"with\":\"other\"}]}";
    const dead_args = try std.json.parseFromSliceLeaky(JsonValue, arena, dead_json, .{});
    const dead = try edit_structured(arena, f, dead_args);
    try testing.expect(!dead.ok);
    try testing.expect(std.mem.find(u8, dead.text, "step 2 has 0 matches") != null);
    // A glob is a search too, also when a folder scopes it and one file is in scope.
    const scoped_json =
        "{\"path\":\"src\",\"glob\":\"calc.zig\",\"find\":\"no_such_text\",\"with\":\"other\"}";
    const scoped_args = try std.json.parseFromSliceLeaky(JsonValue, arena, scoped_json, .{});
    try testing.expect((try edit_structured(arena, f, scoped_args)).ok);

    // Expect failure on single-file steps surfaces edit_match near-match diagnostics.
    const step_json =
        "{\"path\":\"src/calc.zig\",\"steps\":[{\"find\":\"        const total = a + b;\"," ++
        "\"with\":\"    const sum = a + b;\"}],\"expect\":1}";
    const step_args = try std.json.parseFromSliceLeaky(JsonValue, arena, step_json, .{});
    const step_res = try edit_structured(arena, f, step_args);
    try testing.expect(!step_res.ok);
    try testing.expect(std.mem.find(u8, step_res.text, "old not found in src/calc.zig") != null);
    try testing.expect(std.mem.find(u8, step_res.text, "const total = a + b;") != null);
    try testing.expectEqual(@as(usize, 0), mock.write_calls);
}

test "unified_edit: dry=true reports counts without writing or retaining written_files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mock: MockFiles = .{ .entries = &.{
        .{ .path = "src/a.zig", .content = "const old_name = 1;\n" },
        .{ .path = "src/b.zig", .content = "const old_name = 2;\n" },
    } };
    const f = mock.as_files();

    const rep_args = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        \\{"glob":"src/*.zig","find":"old_name","with":"new_name","dry":true}
    ,
        .{},
    );
    const rep_out = try edit_with_writes(arena, f, rep_args);
    try testing.expect(!rep_out.outcome.failed);
    try testing.expectEqual(@as(usize, 0), rep_out.written_files.len);
    const rep_prefix = "dry run: 2 replacements in 2 files";
    try testing.expect(std.mem.startsWith(u8, rep_out.outcome.text, rep_prefix));

    const step_args = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        \\{"glob":"src/*.zig","steps":[{"find":"old_name","with":"new_name"}],"dry":true}
    ,
        .{},
    );
    const step_out = try edit_with_writes(arena, f, step_args);
    try testing.expect(!step_out.outcome.failed);
    try testing.expectEqual(@as(usize, 0), step_out.written_files.len);
    const step_prefix = "dry run: 2 replacements, 0 inserts and 0 deleted lines in 2 files";
    try testing.expect(std.mem.startsWith(u8, step_out.outcome.text, step_prefix));
    try testing.expectEqual(@as(usize, 0), mock.write_calls);
}
test "unified_edit: a folder as path stands for its files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mock: MockFiles = .{ .entries = &.{
        .{ .path = "src/a.zig", .content = "const old_name = 1;\n" },
        .{ .path = "src/b.zig", .content = "const old_name = 2;\n" },
        .{ .path = "docs/c.md", .content = "old_name\n" },
    } };
    for ([_][]const u8{
        \\{"path":"src","find":"old_name","with":"new_name","dry":true}
        ,
        \\{"paths":["src","src/a.zig"],"find":"old_name","with":"new_name","dry":true}
        ,
        \\{"qid":"src","find":"old_name","with":"new_name","dry":true}
        ,
    }) |json| {
        const args = try std.json.parseFromSliceLeaky(JsonValue, arena, json, .{});
        const result = try edit_structured(arena, mock.as_files(), args);
        errdefer std.debug.print("{s}\n{s}\n", .{ json, result.text });
        try testing.expect(result.ok);
        try testing.expect(
            std.mem.startsWith(u8, result.text, "dry run: 2 replacements in 2 files"),
        );
    }
}
test "unified_edit: max_files refuses before writing and path+glob scopes patterns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mock: MockFiles = .{ .entries = &.{
        .{ .path = "src/a.zig", .content = "const x = old_name;\n" },
        .{ .path = "src/b.zig", .content = "const y = old_name;\n" },
        .{ .path = "src/c_test.zig", .content = "const z = old_name;\n" },
    } };
    const f = mock.as_files();

    const over_args = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        \\{"path":"src","glob":"*.zig,!*_test.zig","find":"old_name","with":"new_name","max_files":1}
    ,
        .{},
    );
    const over_out = try edit_with_writes(arena, f, over_args);
    try testing.expect(over_out.outcome.failed);
    try testing.expectEqual(@as(usize, 0), over_out.written_files.len);
    try testing.expectEqual(@as(usize, 0), mock.write_calls);
    try testing.expect(std.mem.find(u8, over_out.outcome.text, "exceeding max_files=1") != null);

    const ok_args = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        \\{"path":"src","glob":"*.zig,!*_test.zig","find":"old_name","with":"new_name","max_files":2}
    ,
        .{},
    );
    const ok_out = try edit_with_writes(arena, f, ok_args);
    try testing.expect(!ok_out.outcome.failed);
    try testing.expectEqual(@as(usize, 2), ok_out.written_files.len);
    const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, ok_out.outcome.details_json, .{});
    try testing.expectEqual(@as(usize, 2), parsed.object.get("by_file").?.array.items.len);
}
test "unified_edit: a glob over the byte limit is an error, not an empty scope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mock: MockFiles = .{ .entries = &.{
        .{ .path = "src/a.zig", .content = "const old_name = 1;\n" },
    } };
    const f = mock.as_files();
    const at_limit: [256]u8 = @splat('a');
    const over: [257]u8 = @splat('a');
    // The limit here is the limit of the glob matcher.
    try testing.expectEqual(1, (try repo_query.expand_glob(arena, &at_limit)).len);
    try testing.expectEqual(0, (try repo_query.expand_glob(arena, &over)).len);

    const Case = struct { path: ?[]const u8 = null, glob: []const []const u8, ok: bool };
    for ([_]Case{
        .{ .glob = &.{&at_limit}, .ok = true },
        .{ .glob = &.{&over}, .ok = false },
        // The folder counts for a pattern with a folder: the matcher gets the joined pattern.
        .{ .path = "src", .glob = &.{&at_limit}, .ok = true },
        .{ .path = "src", .glob = &.{"a/" ++ at_limit[2..]}, .ok = false },
        // A dropped exclusion would edit the files it keeps out.
        .{ .glob = &.{ "src/*.zig", "!" ++ over }, .ok = false },
    }) |case| {
        const json = try std.json.Stringify.valueAlloc(arena, .{
            .path = case.path,
            .glob = case.glob,
            .find = "old_name",
            .with = "new_name",
            .dry = true,
        }, .{ .emit_null_optional_fields = false });
        const args = try std.json.parseFromSliceLeaky(JsonValue, arena, json, .{});
        const result = try edit_structured(arena, f, args);
        errdefer std.debug.print("{s}\n{s}\n", .{ json, result.text });
        try testing.expectEqual(case.ok, result.ok);
        if (!case.ok) {
            try testing.expect(std.mem.find(u8, result.text, "the limit is 256") != null);
        }
    }
}
