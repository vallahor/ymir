//! Unified composable edit engine (`edit{}`): consolidates single-file exact edit, ordered
//! multi-edit, single-step multi-file replace (`replace_all`), and multi-step bulk refactor
//! (`edit_files`) behind one typed `EditMode` / `EditPlan` dispatcher with Tree-sitter `kinds`
//! classification, query `qid` path resolution, atomic per-file validation, and auto-claim hooks.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const languages = @import("../settings/languages.zig");
const grammars = @import("../syntax/grammars.zig");
const ts = @import("../syntax/ts.zig");
const file_helpers = @import("file_helpers.zig");

const Failure = file_helpers.Failure;
const Files = file_helpers.Files;
const Kind = file_helpers.Kind;
const Outcome = file_helpers.Outcome;
const Step = file_helpers.Step;
const Insert = file_helpers.Insert;

pub const EDITS_MAX: usize = 256;
pub const PICK_LINES: u64 = 40;
const AMBIGUITY_SHOWN: usize = 5;
const EXACT_MATCHES_MAX: usize = 1024;
const TREE_DEPTH_MAX: usize = 512;

pub const EDIT_USAGE =
    "edit{path=\"a.zig\", old=\"x\", new=\"y\"} | " ++
    "edit{path=\"a.zig\", edits={{old=\"a\", new=\"b\"}, ...}} | " ++
    "edit{glob=\"src/**/*.zig\" or paths={...} or paths=r.qid, find=\"x\", with=\"y\", " ++
    "regex?, kinds?, expect?, dry?} | " ++
    "edit{glob=\"src/**/*.zig\" or paths={...} or paths=r.qid, " ++
    "steps={{find=..., with=..., regex?, kinds?}, " ++
    "{insert=..., after?|before?, last?, unless?}, {delete=...}}, expect?, dry?}";

/// The closed set of unified `edit{}` execution modes.
pub const EditMode = enum {
    exact,
    replace,
    steps,
};

/// One exact single-file replacement (`old`/`new` or `oldText`/`newText`).
pub const ExactEdit = struct {
    old: []const u8,
    new: []const u8,
    near: u64 = 0,
};

/// Multi-file target selector: glob pattern(s), explicit path list, or query `qid` handle.
pub const TargetSpec = union(enum) {
    glob: []const []const u8,
    paths: []const []const u8,
    qid: []const u8,
};

pub const ExactPlan = struct {
    path: []const u8,
    edits: []const ExactEdit,
    dry: bool = false,
};

pub const ReplacePlan = struct {
    target: TargetSpec,
    find: []const u8,
    repl: []const u8,
    is_regex: bool = false,
    top: u8 = 0,
    keep: ?[3]bool = null,
    expect: ?u32 = null,
    dry: bool = false,
};

pub const StepsPlan = struct {
    target: TargetSpec,
    steps: []const Step,
    expect: ?u32 = null,
    dry: bool = false,
};

/// Typed dispatch union covering all 3 ergonomic forms of `edit{}`.
pub const EditPlan = union(EditMode) {
    exact: ExactPlan,
    replace: ReplacePlan,
    steps: StepsPlan,
};

/// Structured result returned by `edit{}` and serialized to `Outcome.details_json`.
pub const UnifiedEditResult = struct {
    ok: bool,
    mode: ?EditMode = null,
    files_changed: u32 = 0,
    edits_applied: u32 = 0,
    changed_paths: []const []const u8 = &.{},
    written: bool = false,
    text: []const u8 = "",
};

const ExecResult = struct {
    result: UnifiedEditResult,
    read_error: bool = false,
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

const TopField = enum {
    mode,
    path,
    old,
    new,
    oldText,
    newText,
    old_text,
    new_text,
    near,
    edits,
    glob,
    paths,
    qid,
    find,
    with,
    regex,
    kinds,
    steps,
    expect,
    dry,
};

const ExactItemField = enum {
    old,
    new,
    oldText,
    newText,
    old_text,
    new_text,
    near,
};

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

fn parse_near_opt(arena: Allocator, v: ?JsonValue) Allocator.Error!union(enum) {
    ok: u64,
    err: []const u8,
} {
    const x = v orelse return .{ .ok = 0 };
    switch (x) {
        .integer => |i| {
            if (i <= 0) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: near must be a positive 1-based line number, got {d}.\n" ++
                        "Next step: pass a positive line number such as near=42.",
                    .{i},
                ) };
            }
            return .{ .ok = @intCast(i) };
        },
        .float => |f| {
            if (!std.math.isFinite(f) or f <= 0 or @floor(f) != f) {
                return .{ .err = try arena.print(
                    "Error: edit{{}}: near must be a positive 1-based line number, got {d}.\n" ++
                        "Next step: pass a positive line number such as near=42.",
                    .{f},
                ) };
            }
            return .{ .ok = @intFromFloat(f) };
        },
        else => return .{ .err = try arena.print(
            "Error: edit{{}}: near must be a positive line number, got {s}.\n" ++
                "Next step: pass a positive line number such as near=42.",
            .{try value_desc(arena, x)},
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

fn parse_exact_item(
    arena: Allocator,
    obj: std.json.ObjectMap,
    number: usize,
    validate_keys: bool,
) Allocator.Error!union(enum) {
    ok: ExactEdit,
    err: []const u8,
} {
    if (validate_keys) {
        for (obj.keys()) |key| {
            if (std.meta.stringToEnum(ExactItemField, key) == null) {
                return .{ .err = try arena.print(
                    "Error: edit {d}: unknown field \"{s}\".\n" ++
                        "Next step: use old, new, and optional near.",
                    .{ number, key },
                ) };
            }
        }
    }
    const old_short = get(obj, "old");
    const old_camel = get(obj, "oldText");
    const old_snake = get(obj, "old_text");
    const old_count = @as(u8, @intFromBool(old_short != null)) +
        @as(u8, @intFromBool(old_camel != null)) +
        @as(u8, @intFromBool(old_snake != null));
    if (old_count > 1) {
        return .{ .err = try arena.print(
            "Error: edit {d}: duplicate old text field.\n" ++
                "Next step: pass only old=\"...\".",
            .{number},
        ) };
    }
    const new_short = get(obj, "new");
    const new_camel = get(obj, "newText");
    const new_snake = get(obj, "new_text");
    const new_count = @as(u8, @intFromBool(new_short != null)) +
        @as(u8, @intFromBool(new_camel != null)) +
        @as(u8, @intFromBool(new_snake != null));
    if (new_count > 1) {
        return .{ .err = try arena.print(
            "Error: edit {d}: duplicate new text field.\n" ++
                "Next step: pass only new=\"...\".",
            .{number},
        ) };
    }
    const old_val = old_short orelse old_camel orelse old_snake;
    const new_val = new_short orelse new_camel orelse new_snake;
    const old_str = string_of(old_val) orelse {
        return .{ .err = try arena.print(
            "Error: edit {d}: missing required string field old.\n" ++
                "Next step: provide the exact existing text in old=\"...\".",
            .{number},
        ) };
    };
    if (old_str.len == 0) {
        return .{ .err = try arena.print(
            "Error: edit {d}: old must not be empty.\n" ++
                "Next step: provide the non-empty exact bytes to replace.",
            .{number},
        ) };
    }
    const new_str = string_of(new_val) orelse {
        return .{ .err = try arena.print(
            "Error: edit {d}: missing required string field new.\n" ++
                "Next step: provide the replacement text in new=\"...\" (empty string deletes).",
            .{number},
        ) };
    };
    const near: u64 = switch (try parse_near_opt(arena, get(obj, "near"))) {
        .ok => |n| n,
        .err => |msg| return .{ .err = msg },
    };
    return .{ .ok = .{ .old = old_str, .new = new_str, .near = near } };
}

fn parse_target_spec(arena: Allocator, o: std.json.ObjectMap) Allocator.Error!union(enum) {
    ok: TargetSpec,
    err: []const u8,
} {
    const path_val = get(o, "path");
    const glob_val = get(o, "glob");
    const paths_val = get(o, "paths");
    const qid_val = get(o, "qid");
    const count = @as(u8, @intFromBool(path_val != null)) +
        @intFromBool(glob_val != null) +
        @intFromBool(paths_val != null) +
        @intFromBool(qid_val != null);
    if (count == 0) {
        return .{ .err = "Error: edit{}: missing target (path, glob, paths, or qid).\n" ++
            "Next step: pass path=\"src/a.zig\", glob=\"src/**/*.zig\", " ++
            "paths={\"src/a.zig\"}, or paths=r.qid." };
    }
    if (count > 1) {
        return .{ .err = "Error: edit{}: specify only one target (path, glob, paths, or qid).\n" ++
            "Next step: keep a single target field." };
    }
    if (path_val) |pv| {
        const s = string_of(pv) orelse "";
        if (s.len == 0) {
            return .{ .err = "Error: edit{}: path must be a non-empty string.\n" ++
                "Next step: pass a relative path inside the workspace, e.g. path=\"src/a.zig\"." };
        }
        const one = try arena.alloc([]const u8, 1);
        one[0] = s;
        return .{ .ok = .{ .paths = one } };
    }
    if (qid_val) |qv| {
        const s = string_of(qv) orelse "";
        if (s.len == 0) {
            return .{ .err = "Error: edit{}: qid must be a non-empty handle string.\n" ++
                "Next step: pass qid=r.qid from a prior query{} call." };
        }
        return .{ .ok = .{ .qid = s } };
    }
    if (glob_val) |gv| {
        var patterns: std.ArrayList([]const u8) = .empty;
        switch (gv) {
            .string => |s| {
                if (s.len == 0) {
                    return .{ .err = "Error: edit{}: glob pattern must not be empty.\n" ++
                        "Next step: pass a glob such as glob=\"src/**/*.zig\"." };
                }
                try patterns.append(arena, s);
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
                    try patterns.append(arena, item.string);
                }
            },
            else => {
                return .{ .err = "Error: edit{}: glob must be a string or list of strings.\n" ++
                    "Next step: pass glob=\"src/**/*.zig\" or glob={\"src/**/*.zig\"}." };
            },
        }
        return .{ .ok = .{ .glob = patterns.items } };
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
            .exact => switch (tf) {
                .mode,
                .path,
                .old,
                .new,
                .oldText,
                .newText,
                .old_text,
                .new_text,
                .near,
                .edits,
                .dry,
                => true,
                else => false,
            },
            .replace => switch (tf) {
                .mode, .path, .glob, .paths, .qid, .find => true,
                .with, .regex, .kinds, .expect, .dry => true,
                else => false,
            },
            .steps => switch (tf) {
                .mode, .path, .glob, .paths, .qid, .steps, .expect, .dry => true,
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
                    "Next step: set mode to \"exact\", \"replace\", or \"steps\", or omit mode.",
                .{try value_desc(arena, mv)},
            ) };
        };
        break :blk std.meta.stringToEnum(EditMode, ms) orelse {
            return .{ .err = try arena.print(
                "Error: edit{{}}: unknown mode \"{s}\".\n" ++
                    "Next step: set mode to \"exact\", \"replace\", or \"steps\", or omit mode.",
                .{ms},
            ) };
        };
    } else null;

    const has_exact = get(o, "edits") != null or get(o, "old") != null or
        get(o, "oldText") != null or get(o, "old_text") != null or
        get(o, "new") != null or get(o, "newText") != null or get(o, "new_text") != null;
    const has_replace = get(o, "find") != null or get(o, "with") != null;
    const has_steps = get(o, "steps") != null;

    const inferred_count = @as(u8, @intFromBool(has_exact)) +
        @as(u8, @intFromBool(has_replace)) +
        @as(u8, @intFromBool(has_steps));
    if (inferred_count > 1) {
        return .{ .err = "Error: edit{}: cannot mix exact (old/new/edits), replace " ++
            "(find/with), and bulk steps in one call.\n" ++
            "Next step: choose one form: old/new (or edits), find/with, or steps." };
    }
    const mode: EditMode = explicit_mode orelse if (has_steps)
        .steps
    else if (has_replace)
        .replace
    else if (has_exact)
        .exact
    else {
        return .{ .err = "Error: edit{}: missing edit operation (old/new, edits, find/with, " ++
            "or steps).\nNext step: " ++ EDIT_USAGE };
    };

    if (try check_mode_fields(arena, o, mode)) |msg| return .{ .err = msg };
    const dry = truthy(get(o, "dry"));

    switch (mode) {
        .exact => {
            const path = string_of(get(o, "path")) orelse "";
            if (path.len == 0) {
                return .{ .err = "Error: edit{}: exact mode requires a non-empty path string.\n" ++
                    "Next step: pass path=\"src/a.zig\" with old/new or edits={{...}}." };
            }
            const has_single = get(o, "old") != null or get(o, "oldText") != null or
                get(o, "old_text") != null or get(o, "new") != null or
                get(o, "newText") != null or get(o, "new_text") != null or get(o, "near") != null;
            if (get(o, "edits")) |ev| {
                if (has_single) {
                    return .{ .err = "Error: edit{}: specify either edits={{...}} or top-level " ++
                        "old/new, not both.\nNext step: move all edits into the edits list." };
                }
                if (ev != .array or ev.array.items.len == 0) {
                    return .{ .err = "Error: edit{}: edits must be a non-empty list of " ++
                        "{old=..., new=...} tables.\n" ++
                        "Next step: pass edits={{old=\"...\", new=\"...\"}}." };
                }
                if (ev.array.items.len > EDITS_MAX) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: at most {d} edits in one call (got {d}).\n" ++
                            "Next step: split the edits across two edit{{}} calls.",
                        .{ EDITS_MAX, ev.array.items.len },
                    ) };
                }
                var list: std.ArrayList(ExactEdit) = .empty;
                for (ev.array.items, 1..) |item, idx| {
                    if (item != .object) {
                        return .{ .err = try arena.print(
                            "Error: edit {d}: expected a table with old/new fields.\n" ++
                                "Next step: pass {{old=\"...\", new=\"...\"}}.",
                            .{idx},
                        ) };
                    }
                    switch (try parse_exact_item(arena, item.object, idx, true)) {
                        .ok => |ed| try list.append(arena, ed),
                        .err => |msg| return .{ .err = msg },
                    }
                }
                return .{ .ok = .{ .exact = .{ .path = path, .edits = list.items, .dry = dry } } };
            }
            const one = try arena.alloc(ExactEdit, 1);
            one[0] = switch (try parse_exact_item(arena, o, 1, false)) {
                .ok => |ed| ed,
                .err => |msg| return .{ .err = msg },
            };
            return .{ .ok = .{ .exact = .{ .path = path, .edits = one, .dry = dry } } };
        },
        .replace => {
            const target = switch (try parse_target_spec(arena, o)) {
                .ok => |t| t,
                .err => |msg| return .{ .err = msg },
            };
            const find = string_of(get(o, "find")) orelse "";
            const with = string_of(get(o, "with"));
            if (find.len == 0 or with == null) {
                return .{ .err = "Error: edit{}: replace mode requires non-empty string find " ++
                    "and string with.\n" ++
                    "Next step: pass find=\"old\", with=\"new\" with glob, paths, or path." };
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
            return .{ .ok = .{ .replace = .{
                .target = target,
                .find = find,
                .repl = refs.repl,
                .is_regex = is_regex,
                .top = refs.top,
                .keep = keep,
                .expect = expect,
                .dry = dry,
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
            return .{ .ok = .{ .steps = .{
                .target = target,
                .steps = steps,
                .expect = expect,
                .dry = dry,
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

fn resolve_targets(
    arena: Allocator,
    files: Files,
    spec: TargetSpec,
) Failure!ResolvedTargets {
    var raw: std.ArrayList([]const u8) = .empty;
    switch (spec) {
        .glob => |patterns| {
            for (patterns) |pattern| {
                const found = try files.find(arena, pattern, file_helpers.FILES_MAX);
                if (found.err.len > 0) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: find \"{s}\" failed: {s}.\n" ++
                            "Next step: check the glob pattern or pass explicit paths={{...}}.",
                        .{ pattern, found.err },
                    ) };
                }
                if (found.truncated) {
                    return .{ .err = try arena.print(
                        "Error: edit{{}}: glob \"{s}\" matches over {d} files.\n" ++
                            "Next step: narrow the glob pattern or pass explicit paths={{...}}.",
                        .{ pattern, file_helpers.FILES_MAX },
                    ) };
                }
                try raw.appendSlice(arena, found.paths);
            }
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
                            "Next step: run query{{...}} again for a fresh qid, or pass " ++
                            "paths={{...}}.",
                        .{qid},
                    ) };
                },
            }
        },
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var dedup: std.ArrayList([]const u8) = .empty;
    for (raw.items) |path| {
        if (path.len == 0) {
            return .{ .err = "Error: edit{}: empty path in target list.\n" ++
                "Next step: pass non-empty relative paths inside the workspace." };
        }
        if (file_helpers.outside(path)) {
            return .{ .err = try arena.print(
                "Error: edit{{}}: \"{s}\" is outside the project. No file was written.\n" ++
                    "Next step: use a relative path inside the workspace.",
                .{path},
            ) };
        }
        const key = normalize_path_key(path);
        const gop = try seen.getOrPut(arena, key);
        if (!gop.found_existing) try dedup.append(arena, path);
    }
    return .{ .ok = dedup.items };
}

// ---- Exact single-file execution

fn line_number_at(s: []const u8, offset: usize) u32 {
    return @intCast(1 + std.mem.count(u8, s[0..offset], "\n"));
}

fn pick_near_offset(content: []const u8, offsets: []const usize, near: u64) ?usize {
    assert(near > 0);
    var best_dist: u64 = std.math.maxInt(u64);
    var best_off: ?usize = null;
    var tied = false;
    for (offsets) |off| {
        const line: u64 = line_number_at(content, off);
        const dist = if (line >= near) line - near else near - line;
        if (dist > PICK_LINES) continue;
        if (dist < best_dist) {
            best_dist = dist;
            best_off = off;
            tied = false;
        } else if (dist == best_dist) {
            tied = true;
        }
    }
    return if (tied) null else best_off;
}

fn format_ambiguous(
    arena: Allocator,
    content: []const u8,
    offsets: []const usize,
    capped: bool,
    number: usize,
    path: []const u8,
) Allocator.Error![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    const suffix = if (capped) "+" else "";
    try w.print(
        arena,
        "Error: edit {d}: old matches {d}{s} times in {s} (lines ",
        .{ number, offsets.len, suffix, path },
    );
    const shown_nums = @min(offsets.len, 10);
    var first_line: u32 = 1;
    for (offsets[0..shown_nums], 0..) |off, i| {
        const line = line_number_at(content, off);
        if (i == 0) first_line = line;
        if (i > 0) try w.appendSlice(arena, ", ");
        try w.print(arena, "{d}", .{line});
    }
    if (offsets.len > shown_nums or capped) try w.appendSlice(arena, ", ...");
    try w.appendSlice(arena, "). No file was written.");
    for (offsets[0..@min(offsets.len, AMBIGUITY_SHOWN)]) |off| {
        const pv = file_helpers.preview_of(content, off);
        try w.print(arena, "\n  line {d}: {s}", .{ pv.line, pv.text });
    }
    try w.print(
        arena,
        "\nNext step: include more surrounding lines in old to make the match unique, " ++
            "pass near={d}, or use find/with to replace all occurrences.",
        .{first_line},
    );
    return w.items;
}

fn format_missing(
    arena: Allocator,
    original: []const u8,
    ed: ExactEdit,
    number: usize,
    path: []const u8,
) Allocator.Error![]const u8 {
    const stage = if (number > 1) " after earlier staged edits" else "";
    const clue = if (ed.new.len > 0 and std.mem.find(u8, original, ed.new) != null)
        " Note: new already appears in the file."
    else
        "";
    return arena.print(
        "Error: edit {d}: old not found in {s}{s} (must match exact bytes, " ++
            "whitespace included).{s} No file was written.\n" ++
            "Next step: read {s} with read{{path=\"{s}\"}} and retry with exact bytes.",
        .{ number, path, stage, clue, path, path },
    );
}

fn exec_exact(arena: Allocator, files: Files, plan: ExactPlan) Failure!ExecResult {
    if (file_helpers.outside(plan.path)) {
        return .{ .result = .{
            .ok = false,
            .mode = .exact,
            .text = try arena.print(
                "Error: edit{{}}: \"{s}\" is outside the project. No file was written.\n" ++
                    "Next step: use a relative path inside the workspace.",
                .{plan.path},
            ),
        } };
    }
    const read = try files.read(arena, plan.path);
    if (read.binary) {
        return .{ .result = .{
            .ok = false,
            .mode = .exact,
            .text = try arena.print(
                "Error: edit{{}}: \"{s}\" is a binary file and cannot be edited as text.\n" ++
                    "Next step: verify the target path.",
                .{plan.path},
            ),
        } };
    }
    if (read.err.len > 0) {
        return .{
            .read_error = true,
            .result = .{
                .ok = false,
                .mode = .exact,
                .text = try arena.print(
                    "Error: edit{{}}: cannot read \"{s}\": {s}.\n" ++
                        "Next step: verify the file path or create it with " ++
                        "write{{path=\"{s}\", content=\"...\"}}.",
                    .{ plan.path, read.err, plan.path },
                ),
            },
        };
    }
    if (read.content.len > file_helpers.READ_WHOLE_MAX) {
        return .{ .result = .{
            .ok = false,
            .mode = .exact,
            .text = try arena.print(
                "Error: edit{{}}: {s}.\n" ++
                    "Next step: edit smaller chunks or inspect the file size first.",
                .{try file_helpers.over_whole(arena, plan.path, read.content.len)},
            ),
        } };
    }
    const original = read.content;
    var content = original;
    var first_line: u32 = 0;

    for (plan.edits, 1..) |ed, number| {
        var matches: std.ArrayList(usize) = .empty;
        var pos: usize = 0;
        var capped = false;
        while (std.mem.findPos(u8, content, pos, ed.old)) |at| {
            try matches.append(arena, at);
            if (matches.items.len >= EXACT_MATCHES_MAX) {
                capped = true;
                break;
            }
            pos = at + 1;
        }
        if (matches.items.len == 0) {
            return .{ .result = .{
                .ok = false,
                .mode = .exact,
                .text = try format_missing(arena, original, ed, number, plan.path),
            } };
        }
        const chosen: usize = if (matches.items.len == 1)
            matches.items[0]
        else if (ed.near > 0)
            pick_near_offset(content, matches.items, ed.near) orelse {
                return .{ .result = .{
                    .ok = false,
                    .mode = .exact,
                    .text = try format_ambiguous(
                        arena,
                        content,
                        matches.items,
                        capped,
                        number,
                        plan.path,
                    ),
                } };
            }
        else {
            return .{ .result = .{
                .ok = false,
                .mode = .exact,
                .text = try format_ambiguous(
                    arena,
                    content,
                    matches.items,
                    capped,
                    number,
                    plan.path,
                ),
            } };
        };
        if (first_line == 0) first_line = line_number_at(content, chosen);
        content = try std.mem.concat(
            arena,
            u8,
            &.{ content[0..chosen], ed.new, content[chosen + ed.old.len ..] },
        );
    }

    const modified = !std.mem.eql(u8, content, original);
    const changed_paths: []const []const u8 = if (modified) blk: {
        const list = try arena.alloc([]const u8, 1);
        list[0] = plan.path;
        break :blk list;
    } else &.{};

    if (!plan.dry and modified) {
        const why = try files.claim_batch(arena, changed_paths);
        if (why.len > 0) {
            return .{ .result = .{
                .ok = false,
                .mode = .exact,
                .text = try arena.print(
                    "Error: edit{{}}: claim refused: {s}. No file was written.\n" ++
                        "Next step: claim or release conflicting paths before retrying.",
                    .{why},
                ),
            } };
        }
        const write_err = try files.write(arena, plan.path, content);
        if (write_err.len > 0) {
            return .{ .result = .{
                .ok = false,
                .mode = .exact,
                .text = try arena.print(
                    "Error: edit{{}}: write failed for {s}: {s}. No file was written.\n" ++
                        "Next step: check file permissions and workspace claim state.",
                    .{ plan.path, write_err },
                ),
            } };
        }
    }

    const prefix = if (plan.dry) "dry run: " else "";
    const files_changed: u32 = if (modified) 1 else 0;
    const summary = try arena.print(
        "{s}applied {d} edit(s) in {d} file ({s}, line {d})",
        .{ prefix, plan.edits.len, files_changed, plan.path, first_line },
    );
    return .{ .result = .{
        .ok = true,
        .mode = .exact,
        .files_changed = files_changed,
        .edits_applied = @intCast(plan.edits.len),
        .changed_paths = changed_paths,
        .written = !plan.dry and modified,
        .text = summary,
    } };
}

// ---- Multi-file single-step replace execution

const ReplaceFile = struct {
    path: []const u8,
    count: u32,
    line: u32,
    preview: []const u8,
};

fn exec_replace(arena: Allocator, files: Files, plan: ReplacePlan) Failure!ExecResult {
    const targets = switch (try resolve_targets(arena, files, plan.target)) {
        .ok => |paths| paths,
        .err => |msg| return .{ .result = .{ .ok = false, .mode = .replace, .text = msg } },
    };
    const table = try languages.merge(arena, &.{});
    var changed: std.ArrayList(ReplaceFile) = .empty;
    var contents: std.ArrayList([]const u8) = .empty;
    var skipped: [3]u32 = .{ 0, 0, 0 };
    var total: u32 = 0;

    for (targets) |path| {
        const read = try files.read(arena, path);
        if (read.binary) continue;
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
        if (read.content.len > file_helpers.READ_WHOLE_MAX) {
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .text = try arena.print(
                    "Error: edit{{}}: {s}. No file was written.\n" ++
                        "Next step: exclude large files from the target scope.",
                    .{try file_helpers.over_whole(arena, path, read.content.len)},
                ),
            } };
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
        if (res.count == 0) continue;
        const shown = file_helpers.preview_of(read.content, res.first);
        try changed.append(arena, .{
            .path = path,
            .count = res.count,
            .line = shown.line,
            .preview = shown.text,
        });
        try contents.append(arena, res.out);
        total += res.count;
    }

    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "{d} replacements in {d} files", .{ total, changed.items.len });
    if (plan.keep != null) try file_helpers.skipped_line(&w, arena, skipped);
    for (changed.items[0..@min(changed.items.len, file_helpers.SHOWN)]) |f| {
        try w.print(arena, "\n{s}: {d} (line {d}: {s})", .{ f.path, f.count, f.line, f.preview });
    }

    if (plan.expect) |want| {
        if (want != total) {
            return .{ .result = .{
                .ok = false,
                .mode = .replace,
                .text = try arena.print(
                    "Error: edit{{}}: expected {d} replacements, found {s}\n" ++
                        "No file was written.\nNext step: inspect the matches above and " ++
                        "adjust the pattern, target scope, or expect count.",
                    .{ want, w.items },
                ),
            } };
        }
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

    const text = if (plan.dry)
        try std.mem.concat(arena, u8, &.{ "dry run: ", w.items })
    else
        w.items;
    return .{ .result = .{
        .ok = true,
        .mode = .replace,
        .files_changed = @intCast(changed_paths.len),
        .edits_applied = total,
        .changed_paths = changed_paths,
        .written = !plan.dry and changed_paths.len > 0,
        .text = text,
    } };
}

// ---- Multi-step bulk refactor execution

const StepFile = struct {
    path: []const u8,
    replaced: u32,
    inserted: u32,
    deleted: u32,
    line: u32,
    preview: []const u8,
};

fn exec_steps(arena: Allocator, files: Files, plan: StepsPlan) Failure!ExecResult {
    const targets = switch (try resolve_targets(arena, files, plan.target)) {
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

    var changed: std.ArrayList(StepFile) = .empty;
    var contents: std.ArrayList([]const u8) = .empty;
    var writes: std.ArrayList(bool) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var present: std.ArrayList([]const u8) = .empty;
    var big: std.ArrayList([]const u8) = .empty;
    var skipped: [3]u32 = .{ 0, 0, 0 };
    var total_replaced: u32 = 0;
    var read_count: u32 = 0;

    for (targets) |path| {
        const read = try files.read(arena, path);
        if (read.binary) continue;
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
        if (read.content.len > file_helpers.READ_WHOLE_MAX) {
            try big.append(arena, path);
            continue;
        }
        read_count += 1;
        const original = read.content;
        const crlf = std.mem.find(u8, original, "\r\n") != null;
        var s = if (crlf)
            try std.mem.replaceOwned(u8, arena, original, "\r\n", "\n")
        else
            original;

        var replaced: u32 = 0;
        var inserted: u32 = 0;
        var deleted: u32 = 0;
        var had = false;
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
            try missing.append(arena, path);
            continue;
        }
        if (had) try present.append(arena, path);
        for (per, counts) |n, *count| count.* += n;
        if (crlf) s = try std.mem.replaceOwned(u8, arena, s, "\n", "\r\n");
        if (std.mem.eql(u8, s, original) and replaced == 0) continue;

        var diff_at: usize = 0;
        while (diff_at < s.len and diff_at < original.len and s[diff_at] == original[diff_at]) {
            diff_at += 1;
        }
        const shown = file_helpers.preview_of(s, diff_at);
        try changed.append(arena, .{
            .path = path,
            .replaced = replaced,
            .inserted = inserted,
            .deleted = deleted,
            .line = shown.line,
            .preview = shown.text,
        });
        try contents.append(arena, s);
        try writes.append(arena, !std.mem.eql(u8, s, original));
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
    try file_helpers.paths_line(&w, arena, "over 1 MiB (file not changed)", big.items);
    try file_helpers.paths_line(&w, arena, "insert already there", present.items);
    for (changed.items[0..@min(changed.items.len, file_helpers.SHOWN)]) |f| {
        try w.print(
            arena,
            "\n{s}: {d} replaced, {d} inserted, {d} deleted (line {d}: {s})",
            .{ f.path, f.replaced, f.inserted, f.deleted, f.line, f.preview },
        );
    }

    if (plan.expect) |want| {
        const actual = if (has_find) total_replaced else edits_applied;
        if (want != actual) {
            return .{ .result = .{
                .ok = false,
                .mode = .steps,
                .text = try arena.print(
                    "Error: edit{{}}: expected {d} changes, found {s}\nNo file was written.\n" ++
                        "Next step: inspect the step counts above and adjust the steps, target " ++
                        "scope, or expect count.",
                    .{ want, w.items },
                ),
            } };
        }
    }

    var write_names: std.ArrayList([]const u8) = .empty;
    var write_texts: std.ArrayList([]const u8) = .empty;
    for (changed.items, contents.items, writes.items) |f, content, do_write| {
        if (!do_write) continue;
        try write_names.append(arena, f.path);
        try write_texts.append(arena, content);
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

    const changed_paths = try arena.alloc([]const u8, changed.items.len);
    for (changed.items, changed_paths) |f, *out_path| out_path.* = f.path;

    const text = if (plan.dry)
        try std.mem.concat(arena, u8, &.{ "dry run: ", w.items })
    else
        w.items;
    return .{ .result = .{
        .ok = true,
        .mode = .steps,
        .files_changed = @intCast(changed_paths.len),
        .edits_applied = edits_applied,
        .changed_paths = changed_paths,
        .written = !plan.dry and write_names.items.len > 0,
        .text = text,
    } };
}

// ---- Public entry points

fn exec_args(arena: Allocator, files: Files, args: JsonValue) Failure!ExecResult {
    const plan = switch (try parse_plan(arena, args)) {
        .ok => |p| p,
        .err => |msg| return .{ .result = .{ .ok = false, .text = msg } },
    };
    return switch (plan) {
        .exact => |p| exec_exact(arena, files, p),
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
pub fn edit(arena: Allocator, files: Files, args: JsonValue) Failure!Outcome {
    const exec = try exec_args(arena, files, args);
    const details = try std.json.Stringify.valueAlloc(
        arena,
        exec.result,
        .{ .emit_null_optional_fields = false },
    );
    return .{
        .failed = !exec.result.ok,
        .read_error = exec.read_error,
        .text = exec.result.text,
        .details_json = details,
    };
}
