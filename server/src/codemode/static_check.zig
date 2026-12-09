//! The static check: problems found in the parse tree before any call runs. The tree is the
//! one the syntax gate made and the evaluator runs. A problem refuses the whole script, so no
//! half-done effects remain. It checks the literal argument table of each call of a helper
//! with named fields and of each strict catalog tool (`tools.NAME{...}`): an unknown field
//! (with the field the corpus shows is meant, as `git{diff=...}` for `hunks=true`), a missing
//! required field and a literal of the wrong schema type. Skipped: a call under pcall or
//! xpcall, a name the script assigns, a table with a positional item or a computed key, and
//! the tools whose intent the run fixes first (tool_fields.zig): the check at run time sees
//! them.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const NodeId = ast_module.NodeId;
const helpers = @import("helpers.zig");
const forge_helpers = @import("forge_helpers.zig");
const tool_fields = @import("tool_fields.zig");
const name_check = @import("name_check.zig");
const catalog = @import("catalog.zig");
const Tool = catalog.Tool;

/// The most problems one check names; the rest are counted.
pub const PROBLEMS_SHOWN: u32 = 8;

/// An unknown field of a helper that the corpus shows for what another field does, with the
/// fix the problem names.
const Meant = struct { helper: helpers.Helper, field: []const u8, fix: []const u8 };

const HELPER_MEANT = [_]Meant{
    .{ .helper = .git, .field = "diff", .fix = "hunks=true" },
    .{ .helper = .git, .field = "patch", .fix = "hunks=true" },
    .{ .helper = .git, .field = "stat", .fix = "names=true" },
    .{ .helper = .git, .field = "cached", .fix = "staged=true" },
    .{ .helper = .git, .field = "command", .fix = "git.<verb>{...}" },
    .{ .helper = .tests, .field = "test", .fix = "names" },
    .{ .helper = .tests, .field = "tests", .fix = "names" },
};

/// The fields a helper cannot run without, as the static check names them when a literal
/// table lacks one: each field of its argument form that is neither optional nor one of a
/// choice. db has none here (schema=true needs no sql).
const REQUIRED = std.EnumArray(helpers.Helper, []const []const u8).initDefault(&.{}, .{
    .stacks = &.{"pid"},
    .where = &.{"text"},
    .refs = &.{"name"},
    .tail = &.{"path"},
    .read_lines = &.{ "path", "lines" },
    .done = &.{"status"},
    .deliver = &.{"verb"},
    .msg = &.{"text"},
});

/// The first problems of the tree as one text, or null when there are none. `tools` is the
/// run's catalog. A call of `tools.NAME` that names no tool is the name check's (name_check.zig):
/// it knows the run's tools table and the script's own entries.
pub fn check(arena: Allocator, tree: *const Ast, tools: []const Tool) Allocator.Error!?[]const u8 {
    const found = try check_from(arena, tree, 0, tools) orelse return null;
    return found.text;
}

/// The problems a check found: the shown ones as one text, and the count of all of them.
pub const Found = struct { text: []const u8, count: u32 };

/// `check` of the nodes from `first` (the statements of a streamed run not run yet).
pub fn check_from(
    arena: Allocator,
    tree: *const Ast,
    first: u32,
    tools: []const Tool,
) Allocator.Error!?Found {
    const defined = try name_check.defined_of(arena, tree);
    const protected = try name_check.protected_of(arena, tree);
    var problems: std.ArrayList([]const u8) = .empty;
    var positions: Positions = .{ .source = tree.source };
    const kinds = tree.nodes.items(.kind);
    for (kinds[first..], first..) |kind, index| {
        if (kind != .call or protected[index]) continue;
        try call_problems(arena, tree, @intCast(index), &defined, tools, &positions, &problems);
    }
    if (problems.items.len == 0) return null;
    var text: std.ArrayList(u8) = .empty;
    for (problems.items[0..@min(problems.items.len, PROBLEMS_SHOWN)], 0..) |problem, i| {
        if (i > 0) try text.append(arena, '\n');
        try text.appendSlice(arena, problem);
    }
    if (problems.items.len > PROBLEMS_SHOWN) try text.print(
        arena,
        "\n{d} more problems",
        .{problems.items.len - PROBLEMS_SHOWN},
    );
    return .{ .text = text.items, .count = @intCast(problems.items.len) };
}

/// The position of each checked call: the line and the column of its callee. The calls of one
/// callee on one line take its next places in turn.
const Positions = struct {
    source: []const u8,
    /// "LINE NEEDLE": the byte of the line where the next search of the needle starts.
    from: std.StringHashMapUnmanaged(usize) = .empty,

    /// `[string "codemode"]:LINE:COLUMN: ` of the next call of `needle` at `line`.
    fn prefix(
        positions: *Positions,
        arena: Allocator,
        line: u32,
        needle: []const u8,
    ) Allocator.Error![]const u8 {
        const source = positions.source;
        var start: usize = 0;
        var at_line: u32 = 1;
        // Each turn passes one line break: bounded by the source.
        while (at_line < line and start < source.len) : (at_line += 1) {
            const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
            start = @min(end + 1, source.len);
        }
        const rest = source[start..];
        const text = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
        const key = try arena.print("{d} {s}", .{ line, needle });
        const from = positions.from.get(key) orelse 0;
        var column: usize = 1;
        if (from <= text.len) {
            if (std.mem.find(u8, text[from..], needle)) |at| {
                column = from + at + 1;
                try positions.from.put(arena, key, from + at + needle.len);
            }
        }
        return arena.print("[string \"codemode\"]:{d}:{d}: ", .{ line, column });
    }
};

/// One named field of a literal table: its key and its value node.
const Field = struct { key: []const u8, value: NodeId };

/// The named fields of the table of a call's one argument; null: no table, or a table with a
/// positional item or a computed key (its shape is dynamic). A field set to nil is absent.
fn literal_fields(
    arena: Allocator,
    tree: *const Ast,
    call: ast_module.Full,
) Allocator.Error!?[]const Field {
    const args = tree.span_ids(call.list);
    if (args.len == 0) return null;
    return table_fields(arena, tree, args[0], false);
}

/// The named fields of the table node `id`; null: no table, or a table with a positional item
/// or a computed key. Keep nil expect values only to find the last assignment to expect.
fn table_fields(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    keep_nil_expect: bool,
) Allocator.Error!?[]const Field {
    const table = tree.full(id);
    if (table.kind != .table) return null;
    const keys = tree.span_ids(table.list2);
    const values = tree.span_ids(table.list);
    var fields: std.ArrayList(Field) = try .initCapacity(arena, values.len);
    for (values, 0..) |v, i| {
        const key = if (i < keys.len) keys[i] else 0;
        if (key == 0) return null;
        const key_node = tree.full(key);
        if (key_node.kind != .string) return null;
        const text = tree.str_text(@intCast(key_node.v));
        if (tree.nodes.items(.kind)[v] == .nil) {
            if (!keep_nil_expect or
                std.meta.stringToEnum(catalog.ResultOption, text) != .expect) continue;
        }
        fields.appendAssumeCapacity(.{ .key = text, .value = v });
    }
    return fields.items;
}

/// Native catalog tools also callable as bare top-level globals (`read{...}`, `run{...}`).
const BareTool = enum {
    read,
    write,
    edit,
    bash,
    run,
    grep,
    find,
    ls,
    scout,
    lsp,
    skill,
    ask_user,

    fn catalog_name(self: BareTool) []const u8 {
        return switch (self) {
            .run => "bash",
            else => @tagName(self),
        };
    }
};

/// Extra argument keys accepted by `run{}` in addition to `bash`'s schema.
const RunField = enum {
    cmd,
    argv,
    cwd,
    dir,
    env,

    fn schema_kind(self: RunField) SchemaType {
        return switch (self) {
            .cmd, .cwd, .dir => .string,
            .argv => .array,
            .env => .object,
        };
    }

    fn satisfies_command(self: RunField) bool {
        return switch (self) {
            .cmd, .argv => true,
            .cwd, .dir, .env => false,
        };
    }
};

/// The problems of one call, each with its line prefix.
fn call_problems(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    defined: *const name_check.Defined,
    tools: []const Tool,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const node = tree.full(id);
    assert(node.kind == .call);
    // The line of the callee: of the table that `tools.NAME` indexes.
    const callee_node = tree.full(node.a);
    const line_raw = if (callee_node.kind == .index)
        tree.full(callee_node.a).line
    else
        callee_node.line;
    const line: u32 = @intCast(@max(line_raw, 0));
    if (name_check.tools_field(tree, node.a)) |name| {
        if (defined.has("tools")) return;
        const needle = try std.mem.concat(arena, u8, &.{ "tools.", name });
        if (defined.has(needle)) return;
        const bare = std.meta.stringToEnum(BareTool, name_check.unprefixed(name) orelse name);
        const lookup = if (bare) |b| b.catalog_name() else name;
        const is_run = bare == .run;
        return check_tool_call(
            arena,
            tree,
            node,
            line,
            name,
            lookup,
            true,
            is_run,
            tools,
            positions,
            problems,
        );
    }
    const callee = tree.full(node.a);
    if (callee.kind == .index) {
        return check_forge_verb_call(arena, tree, node, callee, line, defined, positions, problems);
    }
    if (callee.kind != .global) return;
    const name = tree.name_text(callee.name);
    if (defined.has(name)) return;
    if (std.meta.stringToEnum(ForgeGlobal, name)) |forge_global| {
        return check_forge_direct_call(
            arena,
            tree,
            node,
            line,
            forge_global,
            positions,
            problems,
        );
    }
    if (helpers.helper_of(name)) |helper| {
        if (try literal_fields(arena, tree, node)) |fields| {
            const prefix = try positions.prefix(arena, line, name);
            if (try helper_problem(arena, helper, fields)) |problem| {
                try problems.append(arena, try std.mem.concat(arena, u8, &.{ prefix, problem }));
                return;
            }
        }
        if (std.meta.stringToEnum(BareTool, name)) |bare| {
            return check_tool_call(
                arena,
                tree,
                node,
                line,
                name,
                bare.catalog_name(),
                false,
                bare == .run,
                tools,
                positions,
                problems,
            );
        }
        return;
    }
    const bare = std.meta.stringToEnum(BareTool, name) orelse return;
    return check_tool_call(
        arena,
        tree,
        node,
        line,
        name,
        bare.catalog_name(),
        false,
        bare == .run,
        tools,
        positions,
        problems,
    );
}

fn check_tool_call(
    arena: Allocator,
    tree: *const Ast,
    node: ast_module.Full,
    line: u32,
    display_name: []const u8,
    lookup_name: []const u8,
    tools_prefix: bool,
    is_run_alias: bool,
    tools: []const Tool,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const call_prefix: []const u8 = if (tools_prefix) "tools." else "";
    const needle = if (tools_prefix)
        try std.mem.concat(arena, u8, &.{ "tools.", display_name })
    else
        display_name;
    const options = try options_problem(arena, tree, node, display_name, call_prefix);
    const resolved = tool_of(tools, display_name) orelse tool_of(tools, lookup_name);
    if (resolved) |tool| strict: {
        if (!tool.strict) break :strict;
        if (std.meta.stringToEnum(tool_fields.Intent, tool.name) != null) break :strict;
        const fields = try literal_fields(arena, tree, node) orelse break :strict;
        const prefix = try positions.prefix(arena, line, needle);
        const label = if (is_run_alias and std.meta.stringToEnum(BareTool, tool.name) == .bash)
            display_name
        else
            tool.name;
        try tool_problems(
            arena,
            tree,
            tool,
            fields,
            prefix,
            call_prefix,
            label,
            is_run_alias,
            problems,
        );
        if (options) |o| try problems.append(arena, try std.mem.concat(arena, u8, &.{
            prefix, call_prefix, o,
        }));
        return;
    }
    const o = options orelse return;
    const prefix = try positions.prefix(arena, line, needle);
    return problems.append(arena, try std.mem.concat(arena, u8, &.{ prefix, call_prefix, o }));
}

/// The options of tools.NAME(args, options, more) or bare NAME(args, options, more), as the call
/// refuses them: a literal structured that is no boolean, or another field with a literal value.
/// A non-nil `more` adds the keys `options` lacks, and both must then be tables: a literal nil,
/// boolean, number or string is refused. A value known only at run time may be nil, so it passes;
/// a repeated key counts once, its last value. "NAME: options must be ...", or null.
fn options_problem(
    arena: Allocator,
    tree: *const Ast,
    call: ast_module.Full,
    name: []const u8,
    call_prefix: []const u8,
) Allocator.Error!?[]const u8 {
    const args = tree.span_ids(call.list);
    if (args.len != 2 and args.len != 3) return null;
    const kinds = tree.nodes.items(.kind);
    const refused = try std.mem.concat(
        arena,
        u8,
        &.{ name, ": options must be {structured=boolean}" },
    );
    if (args.len == 3 and kinds[args[2]] != .nil) {
        for (args[1..3]) |x| switch (kinds[x]) {
            .nil, .true, .false, .int, .float, .string => return refused,
            else => {},
        };
    }
    const fields = try table_fields(arena, tree, args[1], true) orelse return null;
    // The key in its first place, with its last value.
    var last: std.array_hash_map.String(NodeId) = .empty;
    for (fields) |field| try last.put(arena, field.key, field.value);
    if (args.len == 3) {
        if (try table_fields(arena, tree, args[2], true)) |more| {
            const from_options = last.count();
            for (more) |field| {
                if (last.getIndex(field.key)) |at| {
                    if (at < from_options and kinds[last.values()[at]] != .nil) continue;
                }
                try last.put(arena, field.key, field.value);
            }
        }
    }
    for (last.keys(), last.values()) |key, v| {
        const literal = literal_type(kinds[v]) orelse continue;
        switch (std.meta.stringToEnum(catalog.ResultOption, key) orelse {
            return try arena.print(
                "{s}; {s} is not a field of {s}{s}",
                .{ refused, key, call_prefix, name },
            );
        }) {
            .structured => if (literal != .boolean) return refused,
            .expect => {
                if (literal != .string) {
                    return try arena.print(
                        "{s}; {s} is not a field of {s}{s}",
                        .{ refused, key, call_prefix, name },
                    );
                }
                const text = tree.str_text(@intCast(tree.full(v).v));
                const result_expect = std.meta.stringToEnum(catalog.Expect, text) orelse
                    continue; // The call already names invalid expect values.
                const argument = try argument_expect(arena, tree, args[0]) orelse continue;
                if (argument == result_expect) continue;
                return try arena.print("{s}: " ++ catalog.EXPECT_CONFLICT, .{
                    name, argument, result_expect,
                });
            },
        }
    }
    return null;
}

fn argument_expect(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
) Allocator.Error!?catalog.Expect {
    const fields = try table_fields(arena, tree, id, true) orelse return null;
    var argument: ?catalog.Expect = null;
    for (fields) |field| {
        if (std.meta.stringToEnum(catalog.ResultOption, field.key) != .expect) continue;
        const node = tree.full(field.value);
        argument = if (node.kind == .string)
            std.meta.stringToEnum(catalog.Expect, tree.str_text(@intCast(node.v)))
        else
            null;
    }
    return argument;
}

/// The catalog tool of `tools.NAME`, also through a client prefix; null: none.
fn tool_of(tools: []const Tool, name: []const u8) ?Tool {
    const base = name_check.unprefixed(name) orelse name;
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name) or std.mem.eql(u8, tool.name, base)) return tool;
    }
    return null;
}

/// The field problems of a helper with named fields, as its run refuses them: an unknown field
/// meant for another names the fix, then the other unknown fields by name (a typo of a field
/// the call does not give is taken; of a field it gives, it is named), then each missing
/// required field. `expect` is a field of every call. null: none.
fn helper_problem(
    arena: Allocator,
    helper: helpers.Helper,
    fields: []const Field,
) Allocator.Error!?[]const u8 {
    if (helpers.ignores_unknown(helper)) return null;
    const valid = helpers.SPECS.get(helper).fields orelse return null;
    var have: std.StringHashMapUnmanaged(void) = .empty;
    for (fields) |field| try have.put(arena, field.key, {});
    var meant: std.ArrayList([]const u8) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    for (fields) |field| {
        if (helpers.is_field(helper, field.key) or helpers.is_alias(helper, field.key)) continue;
        if (helpers.is_coordination(helper) and tool_fields.is_option(field.key)) continue;
        const fix = if (tool_fields.typo_of(field.key, valid, &.{}, true).len > 0) "" else for (
            HELPER_MEANT,
        ) |m| {
            if (m.helper == helper and std.mem.eql(u8, m.field, field.key)) break m.fix;
        } else "";
        if (fix.len > 0) {
            try meant.append(
                arena,
                try arena.print("unknown field {s} (did you mean {s}?)", .{ field.key, fix }),
            );
        } else {
            try unknown.append(arena, field.key);
        }
    }
    std.mem.sort([]const u8, unknown.items, {}, text_less);
    for (unknown.items) |key| {
        const want = tool_fields.typo_of(key, valid, &.{}, true);
        if (want.len > 0 and !have.contains(want)) {
            try have.put(arena, want, {});
        } else if (want.len > 0) {
            try meant.append(arena, try arena.print(
                "unknown field {s} (did you mean {s}? it is given too)",
                .{ key, want },
            ));
        } else {
            try meant.append(arena, try std.mem.concat(arena, u8, &.{ "unknown field ", key }));
        }
    }
    for (REQUIRED.get(helper)) |field| {
        if (have.contains(field)) continue;
        try meant.append(arena, try std.mem.concat(arena, u8, &.{ field, " is required" }));
    }
    if (meant.items.len == 0) return null;
    return try arena.print(
        "{s}: {s}; fields: {s}",
        .{
            @tagName(helper),
            try std.mem.join(arena, "; ", meant.items),
            try std.mem.join(arena, ", ", valid),
        },
    );
}

/// The problems of a strict tool's literal fields, as its field check at run time raises them
/// (tool_fields.zig), and each literal of a type its schema does not take. The tools with an
/// intent fix (plan, the one that refuses unknown fields) never come here.
fn tool_problems(
    arena: Allocator,
    tree: *const Ast,
    tool: Tool,
    fields: []const Field,
    prefix: []const u8,
    call_prefix: []const u8,
    display_name: []const u8,
    is_run_alias: bool,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const schema = try helpers.schema_fields(arena, tool.schema_json) orelse return;
    var have: std.StringHashMapUnmanaged(void) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    const is_bare = call_prefix.len == 0;
    const bare_kind: ?BareTool = if (is_bare)
        std.meta.stringToEnum(BareTool, display_name)
    else
        null;
    for (fields) |field| {
        if (tool_fields.is_option(field.key)) continue;
        if (is_run_alias) {
            if (std.meta.stringToEnum(RunField, field.key)) |rf| {
                try have.put(arena, field.key, {});
                if (rf.satisfies_command()) try have.put(arena, "command", {});
                continue;
            }
            if (std.mem.eql(u8, field.key, "job")) {
                try have.put(arena, "command", {});
            }
        }
        if (bare_kind) |bk| {
            if (bare_satisfies_required(bk, field.key)) |req_key| {
                try have.put(arena, req_key, {});
            }
            if (is_bare_unified_field(bk, field.key)) {
                try have.put(arena, field.key, {});
                continue;
            }
        }
        try have.put(arena, field.key, {});
        if (!contains(schema.names, field.key)) try unknown.append(arena, field.key);
    }
    std.mem.sort([]const u8, unknown.items, {}, text_less);
    var found: std.ArrayList([]const u8) = .empty;
    for (unknown.items) |k| {
        // An unknown field that is no typo is dropped with a note at run time.
        const want = tool_fields.typo_of(k, schema.names, schema.required, false);
        if (want.len == 0) continue;
        if (have.contains(want)) {
            try found.append(
                arena,
                try arena.print(
                    "unknown field {s} (did you mean {s}? it is given too)",
                    .{ k, want },
                ),
            );
        } else {
            try have.put(arena, want, {});
        }
    }
    for (schema.required) |k| {
        if (have.contains(k)) continue;
        if (bare_kind == .grep and std.mem.eql(u8, k, "pattern")) continue;
        const choices = try tool_fields.choices_of(arena, schema, k);
        try found.append(arena, if (choices.len > 0)
            try arena.print("{s} is required ({s})", .{ k, choices })
        else
            try std.mem.concat(arena, u8, &.{ k, " is required" }));
    }
    if (found.items.len > 0) {
        try problems.append(
            arena,
            try arena.print(
                "{s}{s}{s}: {s}; fields: {s}",
                .{
                    prefix,
                    call_prefix,
                    display_name,
                    try std.mem.join(arena, "; ", found.items),
                    try std.mem.join(arena, ", ", schema.names),
                },
            ),
        );
    }
    var types: std.ArrayList([]const u8) = .empty;
    for (fields) |field| {
        const want = schema_type(schema, field.key) orelse
            (if (is_run_alias)
                if (std.meta.stringToEnum(RunField, field.key)) |rf| rf.schema_kind() else null
            else
                null) orelse
            continue;
        const got = literal_type(tree.nodes.items(.kind)[field.value]) orelse continue;
        if (!wrong_type(want, got)) continue;
        const article = switch (want) {
            .integer, .array, .object => "an",
            .string, .number, .boolean => "a",
        };
        try types.append(arena, try arena.print(
            "{s}{s}{s}: {s} must be {s} {s}, not a {s}",
            .{
                prefix,
                call_prefix,
                display_name,
                field.key,
                article,
                @tagName(want),
                @tagName(got),
            },
        ));
    }
    std.mem.sort([]const u8, types.items, {}, text_less);
    try problems.appendSlice(arena, types.items);
}

const BareReadField = enum {
    whole,
    lines,
    json,
    jsonl,
    tail,
    paths,
    qid,
    batch,
    match,
    match_regex,
    max_bytes,
};
const BareEditField = enum {
    mode,
    old,
    new,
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
const BareGrepField = enum {
    regex,
    glob,
    limit,
    max,
    ext,
    case,
    count,
    depth,
    context,
    kind,
    path,
    pattern,
};

/// Returns the legacy required field satisfied by a bare unified target field, if any.
fn bare_satisfies_required(bare: BareTool, key: []const u8) ?[]const u8 {
    return switch (bare) {
        .read => if (std.meta.stringToEnum(BareReadField, key)) |rf| switch (rf) {
            .paths, .qid, .batch => "path",
            else => null,
        } else null,
        .edit => if (std.meta.stringToEnum(BareEditField, key)) |ef| switch (ef) {
            .glob, .paths, .qid => "path",
            else => null,
        } else null,
        else => null,
    };
}

/// True when `key` is a canonical unified field on bare `read{}`, `edit{}`, or `grep{}`.
fn is_bare_unified_field(bare: BareTool, key: []const u8) bool {
    return switch (bare) {
        .read => std.meta.stringToEnum(BareReadField, key) != null,
        .edit => std.meta.stringToEnum(BareEditField, key) != null,
        .grep => std.meta.stringToEnum(BareGrepField, key) != null,
        else => false,
    };
}

/// The type of a literal value node; null: a value known only at run time.
const LiteralType = enum { boolean, number, string, table };

fn literal_type(kind: ast_module.NodeKind) ?LiteralType {
    return switch (kind) {
        .true, .false => .boolean,
        .int, .float => .number,
        .string => .string,
        .table => .table,
        else => null,
    };
}

const SchemaType = enum { string, integer, number, boolean, array, object };

/// The one schema type of field k ("string", "integer", ...); null: none or several.
fn schema_type(schema: helpers.SchemaFields, k: []const u8) ?SchemaType {
    const property = schema.properties.get(k) orelse return null;
    if (property != .object) return null;
    const t = property.object.get("type") orelse return null;
    if (t != .string) return null;
    return std.meta.stringToEnum(SchemaType, t.string);
}

/// A literal of type `got` cannot be a value of the schema type `want`. A number may be a
/// string field (the call sends its text), and a string a number field (a tool reads "12").
fn wrong_type(want: SchemaType, got: LiteralType) bool {
    return switch (want) {
        .string, .integer, .number => got == .table or got == .boolean,
        .boolean => got != .boolean,
        .array, .object => got != .table,
    };
}

const ForgeGlobal = enum { pr, issue };

fn pr_allowed_fields(verb: forge_helpers.PrVerb) []const []const u8 {
    return switch (verb) {
        .get => &.{ "number", "pr", "repo" },
        .list => &.{ "state", "limit", "page", "repo" },
        .search => &.{ "query", "state", "limit", "repo" },
        .create => &.{ "title", "head", "base", "body", "draft", "repo" },
        .edit => &.{
            "number", "title", "body", "base", "state", "maintainer_can_modify", "repo",
        },
        .close => &.{ "number", "repo" },
        .reopen => &.{ "number", "repo" },
        .merge => &.{ "number", "method", "commit_title", "commit_message", "sha", "repo" },
        .diff => &.{ "number", "repo" },
        .files => &.{ "number", "limit", "repo" },
        .checks => &.{ "number", "ref", "limit", "repo" },
        .comments => &.{ "number", "limit", "repo" },
        .comment => &.{ "number", "body", "repo" },
        .review_comments => &.{ "number", "limit", "repo" },
        .reply => &.{ "number", "comment_id", "body", "repo" },
        .edit_comment => &.{ "comment_id", "body", "review", "repo" },
        .review => &.{ "number", "event", "body", "comments", "repo" },
    };
}

fn issue_allowed_fields(verb: forge_helpers.IssueVerb) []const []const u8 {
    return switch (verb) {
        .get => &.{ "number", "issue", "repo" },
        .list => &.{ "state", "labels", "limit", "page", "repo" },
        .search => &.{ "query", "state", "limit", "repo" },
        .create => &.{ "title", "body", "labels", "assignees", "repo" },
        .edit => &.{
            "number", "title", "body", "state", "state_reason", "labels", "assignees", "repo",
        },
        .close => &.{ "number", "state_reason", "repo" },
        .reopen => &.{ "number", "repo" },
        .comments => &.{ "number", "limit", "repo" },
        .comment => &.{ "number", "body", "repo" },
        .edit_comment => &.{ "comment_id", "body", "repo" },
    };
}

const PR_DIRECT_UNION_FIELDS = [_][]const u8{
    "number", "pr", "query", "state", "limit", "page", "repo",
};

const ISSUE_DIRECT_UNION_FIELDS = [_][]const u8{
    "number", "issue", "query", "state", "labels", "limit", "page", "repo",
};

fn check_forge_verb_call(
    arena: Allocator,
    tree: *const Ast,
    call: ast_module.Full,
    callee: ast_module.Full,
    line: u32,
    defined: *const name_check.Defined,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (callee.v == 0) return;
    const table = tree.full(callee.a);
    if (table.kind != .global) return;
    const global_name = tree.name_text(table.name);
    const forge_global = std.meta.stringToEnum(ForgeGlobal, global_name) orelse return;
    if (defined.has(global_name)) return;
    const verb_name = tree.str_text(@intCast(callee.v));
    const display = try arena.print("{s}.{s}", .{ global_name, verb_name });
    if (defined.has(display)) return;

    const allowed: []const []const u8 = switch (forge_global) {
        .pr => blk: {
            const verb = std.meta.stringToEnum(forge_helpers.PrVerb, verb_name) orelse {
                const prefix = try positions.prefix(arena, line, display);
                var valid_verbs: [std.enums.values(forge_helpers.PrVerb).len][]const u8 = undefined;
                for (std.enums.values(forge_helpers.PrVerb), 0..) |v, i| valid_verbs[i] = v.name();
                try problems.append(arena, try arena.print(
                    "{s}pr: unknown verb {s}; verbs: {s}",
                    .{ prefix, verb_name, try std.mem.join(arena, ", ", &valid_verbs) },
                ));
                return;
            };
            break :blk pr_allowed_fields(verb);
        },
        .issue => blk: {
            const verb = std.meta.stringToEnum(forge_helpers.IssueVerb, verb_name) orelse {
                const prefix = try positions.prefix(arena, line, display);
                var valid_verbs: [std.enums.values(forge_helpers.IssueVerb).len][]const u8 =
                    undefined;
                for (std.enums.values(forge_helpers.IssueVerb), 0..) |v, i| {
                    valid_verbs[i] = v.name();
                }
                try problems.append(arena, try arena.print(
                    "{s}issue: unknown verb {s}; verbs: {s}",
                    .{ prefix, verb_name, try std.mem.join(arena, ", ", &valid_verbs) },
                ));
                return;
            };
            break :blk issue_allowed_fields(verb);
        },
    };
    const fields = try literal_fields(arena, tree, call) orelse return;
    try check_forge_fields(arena, display, fields, allowed, line, positions, problems);
}

fn check_forge_direct_call(
    arena: Allocator,
    tree: *const Ast,
    call: ast_module.Full,
    line: u32,
    forge_global: ForgeGlobal,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const fields = try literal_fields(arena, tree, call) orelse return;
    const alt_key: []const u8 = switch (forge_global) {
        .pr => "pr",
        .issue => "issue",
    };
    const Discriminator = enum { number, pr, issue, query };
    const kinds = tree.nodes.items(.kind);
    var lit_id = false;
    var lit_query = false;
    var any_disc = false;
    for (fields) |field| {
        const disc = std.meta.stringToEnum(Discriminator, field.key) orelse continue;
        const is_id = switch (disc) {
            .number => true,
            .pr => forge_global == .pr,
            .issue => forge_global == .issue,
            .query => false,
        };
        const is_query = disc == .query;
        if (!is_id and !is_query) continue;
        any_disc = true;
        if (literal_type(kinds[field.value]) != null) {
            if (is_id) lit_id = true;
            if (is_query) lit_query = true;
        }
    }
    const name = @tagName(forge_global);
    if (lit_id and lit_query) {
        const prefix = try positions.prefix(arena, line, name);
        try problems.append(arena, try arena.print(
            "{s}{s}: pass either number/{s} or query, not both",
            .{ prefix, name, alt_key },
        ));
        return;
    }
    const allowed: []const []const u8 = switch (forge_global) {
        .pr => if (lit_id)
            pr_allowed_fields(.get)
        else if (lit_query)
            pr_allowed_fields(.search)
        else if (any_disc)
            &PR_DIRECT_UNION_FIELDS
        else
            pr_allowed_fields(.list),
        .issue => if (lit_id)
            issue_allowed_fields(.get)
        else if (lit_query)
            issue_allowed_fields(.search)
        else if (any_disc)
            &ISSUE_DIRECT_UNION_FIELDS
        else
            issue_allowed_fields(.list),
    };
    try check_forge_fields(arena, name, fields, allowed, line, positions, problems);
}

fn check_forge_fields(
    arena: Allocator,
    display: []const u8,
    fields: []const Field,
    allowed: []const []const u8,
    line: u32,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var unknown: std.ArrayList([]const u8) = .empty;
    for (fields) |field| {
        if (!contains(allowed, field.key)) try unknown.append(arena, field.key);
    }
    if (unknown.items.len == 0) return;
    std.mem.sort([]const u8, unknown.items, {}, text_less);
    var parts: std.ArrayList([]const u8) = .empty;
    for (unknown.items) |k| {
        try parts.append(arena, try std.mem.concat(arena, u8, &.{ "unknown field ", k }));
    }
    const prefix = try positions.prefix(arena, line, display);
    try problems.append(arena, try arena.print(
        "{s}{s}: {s}; fields: {s}",
        .{
            prefix,
            display,
            try std.mem.join(arena, "; ", parts.items),
            try std.mem.join(arena, ", ", allowed),
        },
    ));
}

fn contains(list: []const []const u8, k: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, k)) return true;
    }
    return false;
}

fn text_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

const testing = std.testing;
const Parser = @import("../lua/parser.zig");

/// A strict tool: mode is required and has choices; limit is an integer and paths an array.
const TOOLS = [_]Tool{
    .{ .name = "probe", .description = "", .schema_json =
    \\{"type":"object","properties":{"mode":{"enum":["a","b"]},"path":{"type":"string"},"limit":{"type":"integer"},"paths":{"type":"array"},"on":{"type":"boolean"}},"required":["mode"]}
    , .effect = .read, .strict = true },
    .{
        .name = "loose",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"r" ++
            "equired\":[\"path\"]}",
        .effect = .read,
    },
};

fn check_source(arena: Allocator, parser: *Parser, source: []const u8) !?[]const u8 {
    try testing.expect(try parser.parse(source, .{}));
    return check(arena, &parser.ast, &TOOLS);
}

test "codemode static check: an unknown field of a helper refuses the script" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const u = (try check_source(arena, &parser, "local x = 1\ntail{path='a', nn=3}")).?;
    try testing.expectEqualStrings(
        "[string \"codemode\"]:2:1: tail: unknown field nn; fields: path, n, match, regex",
        u,
    );
    // Two calls of one helper on one line: each names its own column.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:13: tail: unknown field nn; fields: path, n, match, regex\n" ++
            "[string \"codemode\"]:1:34: tail: unknown field nn; fields: path, n, match, regex",
        (try check_source(
            arena,
            &parser,
            "local a = 1 tail{path='a', nn=3} tail{path='b', nn=4}",
        )).?,
    );
    // known fields, expect, a computed argument and a positional helper pass
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "tail{path='a', n=3, expect='any'} local t = {zz=1} tail(t) pick({zz=1}, 'a')",
        ),
    );
    // a local named like a helper is no helper call
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "local function tail(t) return t end tail{zz=1}"),
    );
}

test "codemode static check: tools.NAME and async are left to the name check" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A read of tools.NAME that is no tool gives nil.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "print(type(tools.reed))"),
    );
    // async and await are plain names.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "local async = 1 print(async) await(async)"),
    );
}

test "codemode static check: the literal fields of a strict tool" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A missing required field names its choices.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tools.probe: mode is required (a, b); fields: limit, mode, " ++
            "on, path, paths",
        (try check_source(arena, &parser, "tools.probe{path='x'}")).?,
    );
    // A typo of a field given too.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tools.probe: unknown field pth (did you mean path? it is " ++
            "given too); fields: limit, mode, on, path, paths",
        (try check_source(arena, &parser, "tools.probe{mode='a', path='x', pth='y'}")).?,
    );
    // A typo of an absent field is taken; an unknown field is dropped with a note at run time.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "tools.probe{mdoe='a', zz=1, expect='any'}"),
    );
    // A literal of a type the schema does not take; a number for a string field is its text.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tools.probe: limit must be an integer, not a boolean\n" ++
            "[string \"codemode\"]:1:1: tools.probe: on must be a boolean, not a string\n[string " ++
            "\"codemode\"]:1:1: tools.probe: paths must be an array, not a string",
        (try check_source(
            arena,
            &parser,
            "tools.probe{mode='a', path=5, limit=true, paths='a', on='yes'}",
        )).?,
    );
    // Every problem of the script goes into one error, a line each; the client prefix names the
    // tool.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tools.probe: mode is required (a, b); fields: limit, mode, " ++
            "on, path, paths\n[string \"codemode\"]:2:1: tools.probe: limit must be an integer, " ++
            "not a table",
        (try check_source(
            arena,
            &parser,
            "tools.probe{}\ntools.mcp__ymir__probe{mode='b', limit={}}",
        )).?,
    );
    // A tool that is not strict is not checked.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "tools.loose{}"),
    );
}

test "codemode static check: a dynamic shape, pcall and a name the script assigns are skipped" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A dynamic value: its type is known only at run time.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "local v = true tools.probe{mode='a', limit=v}"),
    );
    // A positional item and a computed key.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "tools.probe{'a'} local k = 'mode' tools.probe{[k]='a'} tail{'a', zz=1}",
        ),
    );
    // A call under pcall: the script catches its error.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "pcall(function() tools.probe{} tail{zz=1} end)"),
    );
    // A name the script assigns is its own.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "tools.probe = print tools.probe{} tail = print tail{zz=1}",
        ),
    );
}

test "codemode static check: an unknown helper field meant for another field names the fix" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const git = (try check_source(arena, &parser, "git{diff=true, zz=1}")).?;
    try testing.expect(
        std.mem.startsWith(
            u8,
            git,
            "[string \"codemode\"]:1:1: git: unknown field diff (did you mean hunks=true?); " ++
                "unknown field zz; fields: base, rev,",
        ),
    );
    try testing.expectEqual(null, try check_source(arena, &parser, "git{staged=true}"));
    const cached = (try check_source(arena, &parser, "git{cached=true}")).?;
    errdefer std.debug.print("cached: {s}\n", .{cached});
    try testing.expect(std.mem.find(
        u8,
        cached,
        "unknown field cached (did you mean staged=true?)",
    ) != null);
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tests: unknown field test (did you mean names?); fields: " ++
            "packages, names, seconds",
        (try check_source(arena, &parser, "tests{test='a'}")).?,
    );
}

test "codemode static check: a missing required helper field" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "[string \"codemode\"]:2:1: read_lines: lines is required; fields: path, lines",
        (try check_source(arena, &parser, "text('a')\nread_lines{path='src/a.go'}")).?,
    );
    // The whole script: the second call of where on the line takes its next place.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:26: where: text is required; fields: text, path, glob, max",
        (try check_source(arena, &parser, "text(where{text='zzz'}); where{}")).?,
    );
    // Unknown fields come before the missing required ones.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tail: unknown field zz; path is required; fields: path, " ++
            "n, match, regex",
        (try check_source(arena, &parser, "tail{zz=1}")).?,
    );
    // A typo of an absent required field is taken; of a given field it is named.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "tail{pth='a'}"),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tail: unknown field pth (did you mean path? it is given " ++
            "too); fields: path, n, match, regex",
        (try check_source(arena, &parser, "tail{path='a', pth='b'}")).?,
    );
    // db needs no sql with schema=true; a helper with no required field passes an empty table,
    // also with an options table.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "db{schema=true} git({}, {expect='any'})"),
    );
}

const BARE_TOOLS = [_]Tool{
    .{
        .name = "read",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
            "\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}",
        .effect = .read,
        .strict = true,
    },
    .{
        .name = "write",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
            "\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
        .effect = .write,
        .strict = true,
    },
    .{
        .name = "edit",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
            "\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}}," ++
            "\"required\":[\"path\"]}",
        .effect = .write,
        .strict = true,
    },
    .{
        .name = "bash",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}," ++
            "\"timeout\":{\"type\":\"integer\"}},\"required\":[\"command\"]}",
        .effect = .process,
        .strict = true,
    },
    .{
        .name = "grep",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}," ++
            "\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}",
        .effect = .read,
        .strict = true,
    },
    .{
        .name = "scout",
        .description = "",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
            "\"queries\":{\"type\":\"array\"}},\"required\":[\"path\"]}",
        .effect = .read,
        .strict = true,
    },
};

fn check_bare_source(arena: Allocator, parser: *Parser, source: []const u8) !?[]const u8 {
    try testing.expect(try parser.parse(source, .{}));
    return check(arena, &parser.ast, &BARE_TOOLS);
}

test "codemode static check: bare globals validate required fields, types, and options" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Missing required fields on bare read, write, edit, bash, run, grep, scout.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: read: path is required; fields: limit, path",
        (try check_bare_source(arena, &parser, "read{}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: write: content is required; fields: content, path",
        (try check_bare_source(arena, &parser, "write{path='a.zig'}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: edit: path is required; fields: new, old, path",
        (try check_bare_source(arena, &parser, "edit{old='a', new='b'}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: bash: command is required; fields: command, timeout",
        (try check_bare_source(arena, &parser, "bash{}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: command is required; fields: command, timeout",
        (try check_bare_source(arena, &parser, "run{}")).?,
    );
    // Bare grep{} allows omitting pattern (file-list mode), while tools.grep{} still requires it.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "grep{path='src'}"),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: tools.grep: pattern is required; fields: path, pattern",
        (try check_bare_source(arena, &parser, "tools.grep{path='src'}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: scout: path is required; fields: path, queries",
        (try check_bare_source(arena, &parser, "scout{queries={}}")).?,
    );

    // Type checks on bare globals including run{cmd=..., argv=...} and options tables.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: read: limit must be an integer, not a boolean",
        (try check_bare_source(arena, &parser, "read{path='a.zig', limit=true}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: cmd must be a string, not a boolean",
        (try check_bare_source(arena, &parser, "run{cmd=true}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: argv must be an array, not a string",
        (try check_bare_source(arena, &parser, "run{argv='ls'}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: options must be {structured=boolean}",
        (try check_bare_source(arena, &parser, "run({cmd='ls'}, {structured='yes'})")).?,
    );

    // Valid unified bare calls (read/edit/grep/run), local shadowing, and pcall pass.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(
            arena,
            &parser,
            "run{command='ls'} run{cmd='ls'} run{argv={'ls', 'src'}} " ++
                "read{paths={'a.zig'}, whole=true} read{qid='s1'} " ++
                "edit{path='a.zig', old='a', new='b'} " ++
                "edit{glob='src/*.zig', find='a', with='b', expect=2} " ++
                "edit{qid='s1', find='a', with='b'} " ++
                "grep{path='src', glob='*.zig'} " ++
                "local read = function(t) return t end read{} " ++
                "pcall(function() tools.grep{} end)",
        ),
    );
}

test "codemode static check: pr and issue direct and sub-verb calls" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Valid direct and sub-verb calls pass without false positives.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "pr() pr{} pr{number=88} pr{pr='#88', repo='acme/widget'} " ++
                "pr{query='scroll', state='open'} pr{state='open', limit=10} " ++
                "pr.create{title='Fix', head='feat', base='main'} " ++
                "pr.reply{number=88, comment_id=501, body='Fixed'} " ++
                "pr.merge{number=88, method='squash'} " ++
                "issue() issue{} issue{number=42} issue{query='crash', limit=5} " ++
                "issue.create{title='Bug', labels={'bug'}} " ++
                "issue.edit{number=42, state_reason='completed'} " ++
                "issue.close{number=42}",
        ),
    );

    // Unknown verbs are refused cleanly.
    try testing.expect(std.mem.indexOf(
        u8,
        (try check_source(arena, &parser, "pr.approve{number=88}")).?,
        "pr: unknown verb approve; verbs: ",
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        (try check_source(arena, &parser, "issue.merge{number=42}")).?,
        "issue: unknown verb merge; verbs: ",
    ) != null);

    // Unknown fields on direct and sub-verb calls are caught cleanly.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: pr: unknown field bogus; fields: number, pr, repo",
        (try check_source(arena, &parser, "pr{number=88, bogus=1}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: pr.reply: unknown field extra; " ++
            "fields: number, comment_id, body, repo",
        (try check_source(
            arena,
            &parser,
            "pr.reply{number=88, comment_id=1, body='ok', extra=true}",
        )).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: issue.create: unknown field bogus; " ++
            "fields: title, body, labels, assignees, repo",
        (try check_source(arena, &parser, "issue.create{title='Bug', bogus=1}")).?,
    );

    // Conflicting number + query on direct pr{} / issue{} is rejected.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: pr: pass either number/pr or query, not both",
        (try check_source(arena, &parser, "pr{number=88, query='scroll'}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: issue: pass either number/issue or query, not both",
        (try check_source(arena, &parser, "issue{issue='#42', query='crash'}")).?,
    );

    // Local shadowing and pcall skip forge static checks.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "local pr = { approve = function(t) return t end } pr.approve{bogus=1} " ++
                "local issue = function(t) return t end issue{bogus=1} " ++
                "pcall(function() pr.bogus{x=1} end)",
        ),
    );
}

test {
    _ = @import("run_dispatch.zig");
}
