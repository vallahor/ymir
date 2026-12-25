//! The static check: problems found in the parse tree before any call runs. The tree is the
//! one the syntax gate made and the evaluator runs. A problem refuses the whole script, so no
//! half-done effects remain. It checks the literal argument table of each call of a helper
//! with named fields and of each strict catalog tool (`NAME{...}`): an unknown field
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
const unified_read = @import("unified_read.zig");
const tool_fields = @import("tool_fields.zig");
const name_check = @import("name_check.zig");
const schema_check = @import("schema_check.zig");
const catalog = @import("catalog.zig");
const Tool = catalog.Tool;
const subagent_module = @import("../subagent/subagent.zig");
const route = @import("../subagent/route.zig");
const ParentAction = @import("../prompts/coordination.zig").ParentAction;
/// The most problems one check names; the rest are counted.
pub const PROBLEMS_SHOWN: u32 = 8;

/// An unknown field of a helper that the corpus shows for what another field does, with the
/// fix the problem names.
const Meant = struct { helper: helpers.Helper, field: []const u8, fix: []const u8 };

const HELPER_MEANT = [_]Meant{
    .{ .helper = .git, .field = "diff", .fix = "hunks=true" },
    .{ .helper = .git, .field = "patch", .fix = "hunks=true" },
    .{
        .helper = .git,
        .field = "stat",
        .fix = "git{} already includes diff stat (or git{args={\"diff\", \"--stat\"}})",
    },
    .{ .helper = .git, .field = "cached", .fix = "staged=true" },
    .{ .helper = .git, .field = "command", .fix = "git{args={...}}" },
    .{ .helper = .git, .field = "cmd", .fix = "git{args={...}}" },
    .{ .helper = .tests, .field = "test", .fix = "names" },
    .{ .helper = .tests, .field = "tests", .fix = "names" },
    .{
        .helper = .done,
        .field = "result",
        .fix = "pass task-kind fields directly on done{} " ++
            "(cause, red_green, answer, doc_path, verdict) or put details in summary",
    },
    .{ .helper = .done, .field = "root_cause", .fix = "cause (for fix) or summary" },
    .{ .helper = .done, .field = "reason", .fix = "summary" },
    .{ .helper = .done, .field = "message", .fix = "summary" },
    .{ .helper = .done, .field = "details", .fix = "summary" },
    .{ .helper = .done, .field = "error", .fix = "summary or issues" },
    .{ .helper = .done, .field = "note", .fix = "summary or notes" },
    .{ .helper = .done, .field = "report", .fix = "summary" },
    .{ .helper = .done, .field = "output", .fix = "summary" },
    .{ .helper = .done, .field = "tests", .fix = "red_green or checks" },
    .{ .helper = .done, .field = "test", .fix = "red_green or checks" },
    .{ .helper = .done, .field = "proof", .fix = "red_green or checks" },
    .{ .helper = .done, .field = "evidence", .fix = "red_green or checks" },
    .{ .helper = .done, .field = "files", .fix = "summary (host fills git files)" },
    .{ .helper = .done, .field = "commit", .fix = "summary (host fills git sha)" },
    .{ .helper = .done, .field = "sha", .fix = "summary (host fills git sha)" },
    .{ .helper = .done, .field = "branch", .fix = "summary (host fills git branch)" },
};

/// The fields a helper cannot run without, as the static check names them when a literal
/// table lacks one: each field of its argument form that is neither optional nor one of a
/// choice. db has none here (schema=true needs no sql).
const REQUIRED = std.EnumArray(helpers.Helper, []const []const u8).initDefault(&.{}, .{
    .stacks = &.{"pid"},
    .done = &.{"status"},
    .msg = &.{"text"},
});

/// The first problems of the tree as one text, or null when there are none. `tools` is the
/// run's catalog. A call of a name that is no tool is the name check's (name_check.zig): it
/// knows the run's globals and the script's own entries.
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
        if (protected[index]) continue;
        if (kind == .method_call) {
            try duplicate_key_problems(arena, tree, @intCast(index), &positions, &problems);
        }
        if (kind != .call) continue;
        try call_problems(arena, tree, @intCast(index), &defined, tools, &positions, &problems);
    }
    try schema_check.check_from(arena, tree, first, &defined, protected, &problems);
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
    from: std.hash_map.String(usize) = .empty,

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

/// The depth of nested tables in a method call's argument the duplicate key check walks.
const DUPLICATE_DEPTH_MAX = 4;

/// A literal key given twice in one table of a method call's argument (`:where{path={
/// not_contains="a", not_contains="b"}}`): Lua keeps only the last value, so each is a problem
/// that names the list form of the values.
fn duplicate_key_problems(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const node = tree.full(id);
    assert(node.kind == .method_call);
    if (node.name == 0) return;
    const method = tree.name_text(node.name);
    const line: u32 = @intCast(@max(node.line, 0));
    for (tree.span_ids(node.list)) |arg| {
        try duplicate_keys_of(arena, tree, arg, method, line, positions, problems, 0);
    }
}

/// `duplicate_key_problems` of the table node `id` and of the tables nested in it.
fn duplicate_keys_of(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    method: []const u8,
    line: u32,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
    depth: u32,
) Allocator.Error!void {
    if (depth >= DUPLICATE_DEPTH_MAX) return;
    const table = tree.full(id);
    if (table.kind != .table) return;
    const keys = tree.span_ids(table.list2);
    const values = tree.span_ids(table.list);
    var seen: std.array_hash_map.String(std.ArrayList(NodeId)) = .empty;
    for (values, 0..) |v, i| {
        try duplicate_keys_of(arena, tree, v, method, line, positions, problems, depth + 1);
        const key = if (i < keys.len) keys[i] else 0;
        if (key == 0) continue;
        const key_node = tree.full(key);
        if (key_node.kind != .string) continue;
        const entry = try seen.getOrPut(arena, tree.str_text(@intCast(key_node.v)));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, v);
    }
    for (seen.keys(), seen.values()) |key, given| {
        if (given.items.len < 2) continue;
        var list: std.ArrayList(u8) = .empty;
        for (given.items, 0..) |v, i| {
            if (i > 0) try list.append(arena, ',');
            const item = tree.full(v);
            if (item.kind == .string) {
                try list.print(arena, "\"{s}\"", .{tree.str_text(@intCast(item.v))});
            } else {
                try list.appendSlice(arena, "...");
            }
        }
        try problems.append(arena, try arena.print(
            "{s}{s}: duplicate key {s} in one table: Lua keeps only its last value; " ++
                "give the values as one list: {s}={{{s}}}",
            .{ try positions.prefix(arena, line, method), method, key, key, list.items },
        ));
    }
}

/// Unified bare top-level globals backed by catalog tools (`read{...}`, `run{...}`).
const BareTool = enum {
    read,
    write,
    edit,
    run,
    grep,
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

/// The keys of `run{}` that take the command: one shell line, or a list of arguments that
/// runs with no shell (as `argv`).
const RunCommandKey = enum { cmd, command };

const RUN_COMMAND_NEXT = "\nNext step: run{cmd=\"zig build check\"} or " ++
    "run{argv={\"zig\", \"build\", \"check\"}}";

/// The problems of the command fields of one literal `run{}` call, in the words of the run: a
/// command that is no text and no list, two command keys, and a command list with `argv`.
/// `lead` is the position and the name of the call.
fn run_command_problems(
    arena: Allocator,
    tree: *const Ast,
    fields: []const Field,
    lead: []const u8,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var has_cmd = false;
    var has_command = false;
    var has_list = false;
    var has_argv = false;
    for (fields) |field| {
        if (std.meta.stringToEnum(RunField, field.key)) |run_field| switch (run_field) {
            .argv => has_argv = true,
            .cmd, .cwd, .dir, .env => {},
        };
        const key = std.meta.stringToEnum(RunCommandKey, field.key) orelse continue;
        switch (key) {
            .cmd => has_cmd = true,
            .command => has_command = true,
        }
        const got = literal_type(tree.nodes.items(.kind)[field.value]) orelse continue;
        switch (got) {
            .string, .number => {},
            .table => has_list = true,
            .boolean => try problems.append(arena, try arena.print(
                "{s}: {t} must be a string or a list of strings, not a boolean{s}",
                .{ lead, key, RUN_COMMAND_NEXT },
            )),
        }
    }
    if (has_cmd and has_command) try problems.append(arena, try std.mem.concat(arena, u8, &.{
        lead, ": pass either cmd or command, not both", RUN_COMMAND_NEXT,
    }));
    if (has_list and has_argv) try problems.append(arena, try std.mem.concat(arena, u8, &.{
        lead, ": pass either cmd/command or argv, not both", RUN_COMMAND_NEXT,
    }));
}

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
    // The line of the callee: of the table that `git.NAME` indexes.
    const callee_node = tree.full(node.a);
    const line_raw = if (callee_node.kind == .index)
        tree.full(callee_node.a).line
    else
        callee_node.line;
    const line: u32 = @intCast(@max(line_raw, 0));
    const callee = tree.full(node.a);
    if (callee.kind == .index) {
        return check_namespace_verb_call(
            arena,
            tree,
            node,
            callee,
            line,
            defined,
            positions,
            problems,
        );
    }
    if (callee.kind != .global) return;
    const name = tree.name_text(callee.name);
    if (defined.has(name)) return;
    if (helpers.helper_of(name)) |helper| {
        if (try literal_fields(arena, tree, node)) |fields| {
            if (helper == .msg and has_field(fields, "action")) {
                return check_tool_call(
                    arena,
                    tree,
                    node,
                    line,
                    name,
                    name,
                    false,
                    tools,
                    positions,
                    problems,
                );
            }
            const prefix = try positions.prefix(arena, line, name);
            if (try helper_problem(arena, helper, name, fields)) |problem| {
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
                bare == .run,
                tools,
                positions,
                problems,
            );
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
            bare == .run,
            tools,
            positions,
            problems,
        );
    }
    // Other listed catalog tools (e.g. read_link, custom tools) are bare globals too.
    if (tool_of(tools, name) != null) {
        return check_tool_call(
            arena,
            tree,
            node,
            line,
            name,
            name,
            false,
            tools,
            positions,
            problems,
        );
    }
}

fn check_tool_call(
    arena: Allocator,
    tree: *const Ast,
    node: ast_module.Full,
    line: u32,
    display_name: []const u8,
    lookup_name: []const u8,
    is_run_alias: bool,
    tools: []const Tool,
    positions: *Positions,
    problems: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const call_prefix: []const u8 = "";
    const needle = display_name;
    const options = try options_problem(arena, tree, node, display_name, call_prefix);
    const resolved = tool_of(tools, display_name) orelse tool_of(tools, lookup_name);
    if (resolved) |tool| strict: {
        if (!tool.strict) break :strict;
        if (std.meta.stringToEnum(tool_fields.Intent, tool.name) != null) break :strict;
        const fields = try literal_fields(arena, tree, node) orelse break :strict;
        const prefix = try positions.prefix(arena, line, needle);
        const label = if (is_run_alias) display_name else tool.name;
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

/// The options of NAME(args, options, more) or TABLE.NAME(args, options, more), as the call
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
            if (std.mem.eql(u8, name, "edit"))
                return try arena.print("edit: " ++ catalog.EDIT_ONE_TABLE, .{key});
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

/// The catalog tool named `name`, or null when absent.
fn has_field(fields: []const Field, name: []const u8) bool {
    for (fields) |f| {
        if (std.mem.eql(u8, f.key, name)) return true;
    }
    return false;
}

fn tool_of(tools: []const Tool, name: []const u8) ?Tool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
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
    display_name: []const u8,
    fields: []const Field,
) Allocator.Error!?[]const u8 {
    if (helpers.ignores_unknown(helper)) return null;
    const valid = helpers.SPECS.get(helper).fields orelse return null;
    var have: std.hash_map.String(void) = .empty;
    for (fields) |field| try have.put(arena, field.key, {});
    var meant: std.ArrayList([]const u8) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    for (fields) |field| {
        if (helpers.is_field(helper, field.key) or helpers.is_alias(helper, field.key)) continue;
        if (tool_fields.is_option(field.key)) continue;
        if ((helper == .files or helper == .symbols or helper == .db) and helpers.collection_op_hint(field.key) != null) {
            try meant.append(arena, try arena.print(
                "unknown field {s} ({s})",
                .{ field.key, helpers.collection_op_hint(field.key).? },
            ));
            continue;
        }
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
        } else if (helper == .done) {
            try meant.append(arena, try arena.print(
                "unknown field {s} (put content in summary or a task-kind field: " ++
                    "cause, answer, doc_path, verdict)",
                .{key},
            ));
        } else if ((helper == .files or helper == .symbols or helper == .db) and
            helpers.is_query_column_hint(key))
        {
            try meant.append(arena, try arena.print(
                "unknown field {s} (chain :where{{{s}=...}} on the returned Collection)",
                .{ key, key },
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
            display_name,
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
    var have: std.hash_map.String(void) = .empty;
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
            if (bk == .grep) {
                if (is_bare_unified_field(bk, field.key)) {
                    try have.put(arena, field.key, {});
                    continue;
                }
                try have.put(arena, field.key, {});
                try unknown.append(arena, field.key);
                continue;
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
        if (bare_kind == .grep) {
            if (helpers.collection_op_hint(k)) |hint| {
                try found.append(arena, try arena.print("unknown field {s} ({s})", .{ k, hint }));
            } else {
                const want = tool_fields.typo_of(k, &GREP_FIELD_NAMES, &.{}, true);
                if (want.len > 0) {
                    try found.append(
                        arena,
                        try arena.print("unknown field {s} (did you mean {s}?)", .{ k, want }),
                    );
                } else {
                    try found.append(arena, try arena.print("unknown field {s}", .{k}));
                }
            }
            continue;
        }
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
        const display_fields = if (bare_kind) |bk| switch (bk) {
            .read => tool_fields.READ_FIELDS_TEXT,
            .edit => tool_fields.EDIT_FIELDS_TEXT,
            .grep => tool_fields.GREP_FIELDS_TEXT,
            else => try std.mem.join(arena, ", ", schema.names),
        } else try std.mem.join(arena, ", ", schema.names);
        try problems.append(
            arena,
            try arena.print(
                "{s}{s}{s}: {s}; fields: {s}",
                .{
                    prefix,
                    call_prefix,
                    display_name,
                    try std.mem.join(arena, "; ", found.items),
                    display_fields,
                },
            ),
        );
    }
    var types: std.ArrayList([]const u8) = .empty;
    if (is_run_alias) try run_command_problems(
        arena,
        tree,
        fields,
        try std.mem.concat(arena, u8, &.{ prefix, call_prefix, display_name }),
        &types,
    );
    for (fields) |field| {
        if (is_run_alias and std.meta.stringToEnum(RunCommandKey, field.key) != null) continue;
        const got = literal_type(tree.nodes.items(.kind)[field.value]) orelse continue;
        if (schema_type(schema, field.key) orelse
            (if (is_run_alias)
                if (std.meta.stringToEnum(RunField, field.key)) |rf| rf.schema_kind() else null
            else
                null)) |want|
        {
            const accepts_list = if (bare_kind) |bk| switch (bk) {
                .read, .edit => std.mem.eql(u8, field.key, "path"),
                .grep => std.mem.eql(u8, field.key, "path") or std.mem.eql(u8, field.key, "pattern"),
                else => false,
            } else false;
            if (accepts_list and got == .table) continue;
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
        } else if (schema_type_union(schema, field.key)) |allowed| {
            if (!wrong_type_union(allowed, got)) continue;
            try types.append(arena, try arena.print(
                "{s}{s}{s}: {s} must be {s}, not a {s}",
                .{
                    prefix,
                    call_prefix,
                    display_name,
                    field.key,
                    try format_type_union(arena, allowed),
                    @tagName(got),
                },
            ));
        }
    }
    std.mem.sort([]const u8, types.items, {}, text_less);
    try problems.appendSlice(arena, types.items);
}

pub const BareReadField = enum {
    whole,
    lines,
    json,
    jsonl,
    tail,
    paths,
    qid,
    match,
    match_regex,
    max_bytes,
    huge,
};
pub const BareEditField = enum {
    mode,
    file,
    lines,
    line,
    last,
    replace,
    before,
    after,
    edits,
    seen,
    force,
    glob,
    paths,
    qid,
    find,
    with,
    regex,
    kinds,
    steps,
    max_files,
    expect,
    dry,
    huge,
};
pub const BareGrepField = enum {
    pattern,
    path,
    glob,
    regex,
    icase,
    extract,
    multiline,
    kinds,
    context,
    body,
    binary,
    huge,
};
const GREP_FIELD_NAMES = [_][]const u8{
    "pattern", "path", "glob", "regex", "icase", "extract", "multiline", "kinds", "context", "body",
    "binary",  "huge",
};

/// Returns the legacy required field satisfied by a bare unified target field, if any.
fn bare_satisfies_required(bare: BareTool, key: []const u8) ?[]const u8 {
    return switch (bare) {
        .read => if (std.meta.stringToEnum(BareReadField, key)) |rf| switch (rf) {
            .paths, .qid => "path",
            else => null,
        } else null,
        .edit => if (std.meta.stringToEnum(BareEditField, key)) |ef| switch (ef) {
            // A replace-all without a target covers the files that grep{} searches.
            .file, .glob, .paths, .qid, .find => "path",
            else => null,
        } else null,
        else => null,
    };
}

/// True when `key` is a canonical unified field or safe alias on bare `read`, `edit`, or `grep`.
fn is_bare_unified_field(bare: BareTool, key: []const u8) bool {
    return switch (bare) {
        .read => std.meta.stringToEnum(BareReadField, key) != null or unified_read.is_alias(key),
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

const SchemaTypeSet = std.EnumSet(SchemaType);

/// When a property has `"type": ["integer", "object"]`, returns the non-empty set of allowed types.
fn schema_type_union(schema: helpers.SchemaFields, k: []const u8) ?SchemaTypeSet {
    const property = schema.properties.get(k) orelse return null;
    if (property != .object) return null;
    const t = property.object.get("type") orelse return null;
    if (t != .array) return null;
    var set: SchemaTypeSet = .empty;
    for (t.array.items) |item| {
        if (item != .string) continue;
        if (std.meta.stringToEnum(SchemaType, item.string)) |st| set.insert(st);
    }
    return if (set.count() > 0) set else null;
}

fn wrong_type_union(allowed: SchemaTypeSet, got: LiteralType) bool {
    var it = allowed.iterator();
    while (it.next()) |want| {
        if (!wrong_type(want, got)) return false;
    }
    return true;
}

fn format_type_union(arena: Allocator, allowed: SchemaTypeSet) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = allowed.iterator();
    while (it.next()) |want| {
        if (out.items.len > 0) try out.appendSlice(arena, " or ");
        try out.appendSlice(arena, @tagName(want));
    }
    return out.items;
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

/// The names of the `subagent.<verb>` calls, in the order of the verbs.
const SUBAGENT_VERB_NAMES = blk: {
    const names = @typeInfo(subagent_module.Verb).@"enum".field_names;
    var out: [names.len][]const u8 = undefined;
    for (names, 0..) |name, i| out[i] = name;
    break :blk out;
};

const SUBAGENT_VERB_NEXT = "call one of these verbs; text(subagent.list{}) shows the runs.";

/// A `subagent.<name>` that is no verb, with the call that does what the name says.
const SubagentVerbMeant = enum {
    activity,
    brief,
    steer,
    send,
    @"resume",
    restart,
    stop,
    kill,
    start,

    fn fix(self: SubagentVerbMeant) []const u8 {
        return switch (self) {
            .activity => ParentAction.text(.activity, ParentAction.ANY_ID),
            .brief => ParentAction.text(.brief, ParentAction.ANY_ID),
            .steer, .send => ParentAction.text(.message, ParentAction.ANY_ID),
            .@"resume", .restart => ParentAction.text(.@"resume", ParentAction.ANY_ID),
            .stop, .kill => ParentAction.text(.cancel, ParentAction.ANY_ID),
            .start => "subagent.code{task=\"...\"}",
        };
    }
};

/// The problem of a `subagent.<name>` call whose name is no verb: the call that is meant (or
/// the verb the name is near), each verb, and the next step.
fn subagent_verb_unknown(
    arena: Allocator,
    verb_name: []const u8,
    lead: []const u8,
) Allocator.Error![]const u8 {
    const verbs = try std.mem.join(arena, ", ", &SUBAGENT_VERB_NAMES);
    if (std.meta.stringToEnum(SubagentVerbMeant, verb_name)) |meant| {
        return arena.print(
            "{s}: unknown verb (did you mean {s}?); verbs: {s}\nNext step: {s}",
            .{ lead, meant.fix(), verbs, meant.fix() },
        );
    }
    const near = tool_fields.typo_of(verb_name, &SUBAGENT_VERB_NAMES, &.{}, true);
    if (near.len > 0) {
        return arena.print(
            "{s}: unknown verb (did you mean subagent.{s}?); verbs: {s}\n" ++
                "Next step: subagent.{s}{{...}}",
            .{ lead, near, verbs, near },
        );
    }
    return arena.print(
        "{s}: unknown verb; verbs: {s}\nNext step: {s}",
        .{ lead, verbs, SUBAGENT_VERB_NEXT },
    );
}

const SubagentManageVerb = enum {
    list,
    status,
    cancel,
    wait,
    handoff,
    cleanup,

    fn helper(self: SubagentManageVerb) helpers.Helper {
        return switch (self) {
            .list => .subagent_list,
            .status => .subagent_status,
            .cancel => .subagent_cancel,
            .wait => .subagent_wait,
            .handoff => .subagent_handoff,
            .cleanup => .subagent_cleanup,
        };
    }
};

const NamespaceGlobal = enum { subagent, git, workflow };

fn check_namespace_verb_call(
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
    const ns = std.meta.stringToEnum(NamespaceGlobal, global_name) orelse return;
    if (defined.has(global_name)) return;
    const verb_name = tree.str_text(@intCast(callee.v));
    const display = try arena.print("{s}.{s}", .{ global_name, verb_name });
    if (defined.has(display)) return;

    switch (ns) {
        .subagent => {
            const verb = std.meta.stringToEnum(SubagentManageVerb, verb_name) orelse {
                // A start verb or msg: its run checks the fields.
                if (std.meta.stringToEnum(subagent_module.Verb, verb_name) != null) return;
                // A removed name: the name check names its replacement.
                if (route.RemovedCall.parse_subagent_field(verb_name) != null) return;
                if (defined.runtime_names) return;
                const prefix = try positions.prefix(arena, line, display);
                try problems.append(arena, try subagent_verb_unknown(
                    arena,
                    verb_name,
                    try std.mem.concat(arena, u8, &.{ prefix, display }),
                ));
                return;
            };
            const fields = try literal_fields(arena, tree, call) orelse return;
            if (try helper_problem(arena, verb.helper(), display, fields)) |problem| {
                const prefix = try positions.prefix(arena, line, display);
                try problems.append(arena, try std.mem.concat(arena, u8, &.{ prefix, problem }));
            }
            return;
        },
        .git => {
            const name = try arena.dupe(u8, verb_name);
            std.mem.replaceScalar(u8, name, '_', '-');
            const prefix = try positions.prefix(arena, line, display);
            try problems.append(arena, try arena.print(
                "{s}{s} does not exist: git takes the git command line as a list.\n" ++
                    "Next step: git{{\"{s}\", ...}} or git{{args={{\"{s}\", ...}}, " ++
                    "dir=\"path/to/repo\"}}",
                .{ prefix, display, name, name },
            ));
            return;
        },
        .workflow => {
            const verb = std.meta.stringToEnum(SubagentManageVerb, verb_name) orelse return;
            const fields = try literal_fields(arena, tree, call) orelse return;
            if (try helper_problem(arena, verb.helper(), display, fields)) |problem| {
                const prefix = try positions.prefix(arena, line, display);
                try problems.append(arena, try std.mem.concat(arena, u8, &.{ prefix, problem }));
            }
            return;
        },
    }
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
    const u = (try check_source(arena, &parser, "local x = 1\nprocs{match='a', nn=3}")).?;
    try testing.expectEqualStrings(
        "[string \"codemode\"]:2:1: procs: unknown field nn; fields: match, regex",
        u,
    );
    // Two calls of one helper on one line: each names its own column.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:13: procs: unknown field nn; fields: match, regex\n" ++
            "[string \"codemode\"]:1:36: procs: unknown field nn; fields: match, regex",
        (try check_source(
            arena,
            &parser,
            "local a = 1 procs{match='a', nn=3} procs{match='b', nn=4}",
        )).?,
    );
    // known fields, expect, a computed argument and a positional helper pass
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "procs{match='a', regex=true, expect='any'} local t = {zz=1} procs(t) pick({zz=1}, 'a')",
        ),
    );
    // a local named like a helper is no helper call
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "local function procs(t) return t end procs{zz=1}"),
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
        "[string \"codemode\"]:1:1: probe: mode is required (a, b); fields: limit, mode, " ++
            "on, path, paths",
        (try check_source(arena, &parser, "probe{path='x'}")).?,
    );
    // A typo of a field given too.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: probe: unknown field pth (did you mean path? it is " ++
            "given too); fields: limit, mode, on, path, paths",
        (try check_source(arena, &parser, "probe{mode='a', path='x', pth='y'}")).?,
    );
    // A typo of an absent field is taken; an unknown field is dropped with a note at run time.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "probe{mdoe='a', zz=1, expect='any'}"),
    );
    // A literal of a type the schema does not take; a number for a string field is its text.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: probe: limit must be an integer, not a boolean\n" ++
            "[string \"codemode\"]:1:1: probe: on must be a boolean, not a string\n[string " ++
            "\"codemode\"]:1:1: probe: paths must be an array, not a string",
        (try check_source(
            arena,
            &parser,
            "probe{mode='a', path=5, limit=true, paths='a', on='yes'}",
        )).?,
    );
    // Every problem of the script goes into one error, a line each.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: probe: mode is required (a, b); fields: limit, mode, " ++
            "on, path, paths\n[string \"codemode\"]:2:1: probe: limit must be an integer, " ++
            "not a table",
        (try check_source(
            arena,
            &parser,
            "probe{}\nprobe{mode='b', limit={}}",
        )).?,
    );
    // A tool that is not strict is not checked.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "loose{}"),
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
        try check_source(arena, &parser, "local v = true probe{mode='a', limit=v}"),
    );
    // A positional item and a computed key.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "probe{'a'} local k = 'mode' probe{[k]='a'} procs{'a', zz=1}",
        ),
    );
    // A call under pcall: the script catches its error.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "pcall(function() probe{} procs{zz=1} end)"),
    );
    // A name the script assigns is its own.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "probe = print probe{} procs = print procs{zz=1}",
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
    // limit= is an alias of log=, as cwd= is of dir=.
    try testing.expectEqual(null, try check_source(arena, &parser, "git{limit=3, cwd='d'}"));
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
        "[string \"codemode\"]:2:1: stacks: pid is required; fields: pid",
        (try check_source(arena, &parser, "text('a')\nstacks{}")).?,
    );
    // The whole script: the second call of msg on the line takes its next place.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:23: msg: text is required; fields: to, text, call, reply, urgent",
        (try check_source(arena, &parser, "text(msg{text='ok'}); msg{}")).?,
    );
    // Unknown fields come before the missing required ones.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: stacks: unknown field zz; pid is required; fields: pid",
        (try check_source(arena, &parser, "stacks{zz=1}")).?,
    );
    // A typo of an absent required field is taken; of a given field it is named.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "msg{txet='a'}"),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: msg: unknown field txet (did you mean text? it is given " ++
            "too); fields: to, text, call, reply, urgent",
        (try check_source(arena, &parser, "msg{text='a', txet='b'}")).?,
    );
    // query accepts db + schema=true or sql=; a helper with no required field passes an empty
    // table, also with an options table.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "query{db='app.db', schema=true} git({}, {expect='any'})"),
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
            "\"lines\":{\"type\":\"array\"},\"replace\":{\"type\":\"string\"}}," ++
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
};

/// The problem text of a check that must find one.
fn problem_of(found: ?[]const u8) error{TestUnexpectedResult}![]const u8 {
    return found orelse error.TestUnexpectedResult;
}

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

    // Missing required fields on bare read, write, edit, run, grep.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: read: path is required; fields: " ++
            tool_fields.READ_FIELDS_TEXT,
        (try check_bare_source(arena, &parser, "read{}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: write: content is required; fields: content, path",
        (try check_bare_source(arena, &parser, "write{path='a.zig'}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: edit: path is required; fields: path, lines, line, last, " ++
            "replace, before, after, edits, seen, glob, paths, qid, find, with, regex, kinds, " ++
            "steps, max_files, expect, dry, huge",
        (try check_bare_source(arena, &parser, "edit{lines={1, 2}, replace='b'}")).?,
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(
            arena,
            &parser,
            "edit{path='a.zig', lines={1, 2}, replace='b', seen='lint'}",
        ),
    );

    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: command is required; fields: command, timeout",
        (try check_bare_source(arena, &parser, "run{}")).?,
    );
    // Bare grep{} allows omitting pattern (file-list mode).
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "grep{path='src'}"),
    );

    // Type checks on bare globals including run{cmd=..., argv=...} and options tables.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: read: limit must be an integer, not a boolean",
        (try check_bare_source(arena, &parser, "read{path='a.zig', limit=true}")).?,
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: cmd must be a string or a list of strings, not a " ++
            "boolean" ++ RUN_COMMAND_NEXT,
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
                "edit{path='a.zig', lines={1, 2}, replace='b'} " ++
                "edit{glob='src/*.zig', find='a', with='b', expect=2} " ++
                "edit{qid='s1', find='a', with='b'} " ++
                "grep{path='src', glob='*.zig'} " ++
                "local read = function(t) return t end read{} " ++
                "pcall(function() read{} end)",
        ),
    );
}

test "codemode static check: lane1 region table, grep/read parity, and revived aliases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    const harness_tools = @import("../harness/catalog.zig").TOOLS;
    var real_tools: [harness_tools.len]Tool = undefined;
    for (harness_tools, 0..) |ht, i| {
        real_tools[i] = .{
            .name = ht.name,
            .description = ht.description,
            .schema_json = ht.schema_json,
            .effect = switch (ht.effect) {
                .read => .read,
                .write => .write,
                .process => .process,
                .agents => .agents,
            },
            .strict = true,
        };
    }
    // D-01: read{region={line=N, context?}} and region=N both pass; region=true fails.
    try testing.expect(try parser.parse(
        "read{path='a.zig', region=12} " ++
            "read{path='a.zig', region={line=12}} " ++
            "read{path='a.zig', region={line=12, context=4}}",
        .{},
    ));
    try testing.expectEqual(@as(?[]const u8, null), try check(arena, &parser.ast, &real_tools));

    try testing.expect(try parser.parse("read{path='a.zig', region=true}", .{}));
    const bad_region = (try check(arena, &parser.ast, &real_tools)).?;
    try testing.expect(std.mem.indexOf(u8, bad_region, "region must be") != null);

    // L-05 / L-04: patterns/expand/body/literal pass against real catalog schemas.
    try testing.expect(try parser.parse(
        "grep{pattern={'a', 'b'}, regex=false} " ++
            "grep{pattern='x', body=true}",
        .{},
    ));
    try testing.expectEqual(@as(?[]const u8, null), try check(arena, &parser.ast, &real_tools));
    // Confirm phantom fields are not in BareReadField / BareGrepField.
    try testing.expect(std.meta.stringToEnum(BareReadField, "batch") == null);
    try testing.expect(std.meta.stringToEnum(BareGrepField, "kind") == null);
    try testing.expect(std.meta.stringToEnum(BareGrepField, "patterns") == null);
    try testing.expect(std.meta.stringToEnum(BareGrepField, "expand") == null);
    try testing.expect(std.meta.stringToEnum(BareGrepField, "where") == null);
    try testing.expect(std.meta.stringToEnum(BareGrepField, "body") != null);
    try testing.expect(std.meta.stringToEnum(BareGrepField, "pattern") != null);
    // V-04: expect/always options pass static_check.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "procs{match='zig', always=true}",
        ),
    );
    // V-01..V-10: all revived runtime aliases pass static_check.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "wait{id='w1'} wait{run='w1'} " ++
                "tests{filter='a'} tests{only='a'} tests{run='a'} " ++
                "tests{filters={'a'}, timeout=60} " ++
                "headless{timeout=30} gate{timeout=30} " ++
                "query{db='app.db', sql='SELECT 1', args={1}} query{db='app.db', schema=true} " ++
                "query{table='files', filter={lang='zig'}, fields={'path'}, " ++
                "sort='path', max=10, skip=0} " ++
                "query{table='files', cols={'path'}, order_by='path', take=5} " ++
                "query{table='files', columns={'path'}} " ++
                "git{cwd='.', limit=5, ref='HEAD'} git{n=5} " ++
                "transcript{run='w1', tail=10, match='err'} transcript{id='w1', pattern='err'} " ++
                "wait_for{cmd='echo ok', pattern='ok', timeout=5} " ++
                "procs{pattern='zig'} " ++
                "lessons{about='x', n=5} " ++
                "disk{path='.'}",
        ),
    );
}
test "codemode static check: query files kind/depth, column hints, and forgiving aliases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    // Valid ergonomic calls pass static precheck without false positives.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "files{path='src', depth=1}:where{kind='dir'} " ++
                "files{path='.'}:where{path={contains='main.zig'}} " ++
                "db{from='procs'}:where{cmd={contains='zig'}} " ++
                "procs{match='zig|sleep', regex=true} " ++
                "subagent.list{limit=10, offset=20} " ++
                "subagent.status{run='yw_123'} " ++
                "git{'merge', '--ff-only', 'feat'}",
        ),
    );
    // Removed query/collection fields on files/symbols/db/grep fail strictly with Collection hints.
    for ([_][]const u8{
        "files{path='.', where={ext='zig'}}",
        "symbols{path='src', group='callee', agg={n='count'}}",
        "db{from='backlog', limit=10}",
        "grep{pattern='foo', where={path='a.zig'}}",
    }) |bad_call| {
        const msg = try check_bare_source(arena, &parser, bad_call);
        try testing.expect(msg != null);
        try testing.expect(std.mem.find(u8, msg.?, "Collection") != null);
    }
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(
            arena,
            &parser,
            "read{path='a.zig', full=true} read{paths={'a.zig'}, full=true}",
        ),
    );

    // Unknown top-level query field that is a known table column hints to put it inside where.
    const sym_col = (try check_source(
        arena,
        &parser,
        "symbols{lines=10}",
    )).?;
    try testing.expect(
        std.mem.find(u8, sym_col, "chain :where{lines=...} on the returned Collection") != null,
    );
    const files_name = (try check_source(
        arena,
        &parser,
        "files{name='a.zig'}",
    )).?;
    try testing.expect(
        std.mem.find(u8, files_name, "chain :where{name=...} on the returned Collection") != null,
    );

    // Unknown fields on subagent.list and subagent.status are still caught.
    try testing.expect(std.mem.find(
        u8,
        (try check_source(arena, &parser, "subagent.list{bogus=1}")).?,
        "subagent.list: unknown field bogus",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try check_source(arena, &parser, "subagent.status{bogus=1}")).?,
        "subagent.status: unknown field bogus",
    ) != null);
    // Cross-tool path/paths symmetry and positional string shorthand on check{} and claim{}.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "check{path='a.zig'} check('a.zig') claim{path='a.zig'} claim('a.zig')",
        ),
    );
    try testing.expect(std.mem.find(
        u8,
        (try check_source(arena, &parser, "check{bogus='a.zig'}")).?,
        "check: unknown field bogus",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try check_source(arena, &parser, "claim{bogus='a.zig'}")).?,
        "claim: unknown field bogus",
    ) != null);
}

test {
    _ = @import("run_dispatch.zig");
}

test "codemode static check: git cmd and query sql guide to the right calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expect(std.mem.find(
        u8,
        (try check_bare_source(arena, &parser, "git{cmd='log -n 5'}")).?,
        "unknown field cmd (did you mean git{args={...}}?)",
    ) != null);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "git{args={'log', '-n', '5'}, dir='.'}"),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "git{'status', '-s', dir='.', expect='any'}"),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "workflow.status{id='w1'}"),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "workflow.cancel{id='w1'}"),
    );
    const bad_wf_status =
        (try check_bare_source(arena, &parser, "workflow.status{id='w1', zz=1}")).?;
    try testing.expect(std.mem.find(u8, bad_wf_status, "unknown field zz") != null);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "workflow.start{name='lane', task='t'}"),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(
            arena,
            &parser,
            "query{db='app.db', sql='SELECT 1', schema=false, args={1}}",
        ),
    );
}

test "codemode static check: run accepts string array in cmd while rejecting booleans" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "run{cmd={'zig', 'build', 'check'}}"),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_bare_source(arena, &parser, "run{command={'zig', 'build', 'check'}}"),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: cmd must be a string or a list of strings, not a " ++
            "boolean\nNext step: run{cmd=\"zig build check\"} or " ++
            "run{argv={\"zig\", \"build\", \"check\"}}",
        try problem_of(try check_bare_source(arena, &parser, "run{cmd=true}")),
    );
    // The run refuses these too; the check names them before any call runs.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: pass either cmd/command or argv, not both" ++
            RUN_COMMAND_NEXT,
        try problem_of(try check_bare_source(arena, &parser, "run{cmd={'zig'}, argv={'build'}}")),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: run: pass either cmd or command, not both" ++
            RUN_COMMAND_NEXT,
        try problem_of(try check_bare_source(arena, &parser, "run{cmd='zig', command='zig'}")),
    );
}

test "codemode static check: an unknown subagent verb names the verbs and the call meant" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const verbs = "code, fix, investigate, design, docs, review, eval, summarize, specialist, " ++
        "orchestrator, list, status, msg, cancel, wait, handoff, cleanup";
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: subagent.steer: unknown verb (did you mean " ++
            "msg{to=\"...\", text=\"...\"}?); verbs: " ++ verbs ++
            "\nNext step: msg{to=\"...\", text=\"...\"}",
        try problem_of(try check_source(arena, &parser, "subagent.steer{id='yw_a', text='go on'}")),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: subagent.activity: unknown verb (did you mean " ++
            "subagent.status{id=\"...\", activity=true}?); verbs: " ++ verbs ++
            "\nNext step: subagent.status{id=\"...\", activity=true}",
        try problem_of(try check_source(arena, &parser, "subagent.activity{id='yw_a'}")),
    );
    // A name near a verb names that verb; a far name names the verbs only.
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: subagent.statsu: unknown verb (did you mean " ++
            "subagent.status?); verbs: " ++ verbs ++ "\nNext step: subagent.status{...}",
        try problem_of(try check_source(arena, &parser, "subagent.statsu{id='yw_a'}")),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: subagent.zzqqxx: unknown verb; verbs: " ++ verbs ++
            "\nNext step: " ++ SUBAGENT_VERB_NEXT,
        try problem_of(try check_source(arena, &parser, "subagent.zzqqxx{}")),
    );
    // Each verb passes, and so does a table of the script's own.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(
            arena,
            &parser,
            "subagent.code{task='x'} subagent.msg{to='yw_a', text='x'} subagent.list{}",
        ),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "subagent = {steer = print} subagent.steer{id='yw_a'}"),
    );
}

test "codemode static check: a git.<name> call names the git{...} form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: git.log does not exist: git takes the git command line " ++
            "as a list.\nNext step: git{\"log\", ...} or git{args={\"log\", ...}, " ++
            "dir=\"path/to/repo\"}",
        try problem_of(try check_source(arena, &parser, "git.log{limit=3}")),
    );
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1:1: git.rev_parse does not exist: git takes the git command " ++
            "line as a list.\nNext step: git{\"rev-parse\", ...} or " ++
            "git{args={\"rev-parse\", ...}, dir=\"path/to/repo\"}",
        try problem_of(try check_source(arena, &parser, "git.rev_parse{ref='HEAD'}")),
    );
    // A script that defines its own git table calls its own function.
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check_source(arena, &parser, "git = {log = print} git.log{limit=3}"),
    );
}

// The contract of `ParentAction`: the host tells a parent these calls, so each must be a call
// that the check takes, with fields that the check knows.
test "codemode static check: every parent action is a call the check takes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    for (std.enums.values(ParentAction.Tag)) |tag| {
        const shown = try arena.print("{f}", .{ParentAction.of(tag, "yw_a")});
        errdefer std.debug.print("parent action {t}: {s}\n", .{ tag, shown });
        // `N` stands for a number that the parent gives.
        const call = if (std.mem.find(u8, shown, "=N")) |at|
            try std.mem.concat(arena, u8, &.{ shown[0..at], "=1", shown[at + 2 ..] })
        else
            shown;
        try testing.expect(std.mem.endsWith(u8, call, "}"));
        try testing.expectEqual(
            @as(?[]const u8, null),
            try check_bare_source(arena, &parser, call),
        );
        // The check reads this call: a field that is none of its fields is a problem.
        const wrong = try std.mem.concat(arena, u8, &.{
            call[0 .. call.len - 1], ", zzqqxx=1}",
        });
        const problem = (try check_bare_source(arena, &parser, wrong)) orelse
            return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, problem, "unknown field zzqqxx") != null);
    }
}

test "codemode static check: run{job=..., wait=true} accepts boolean or number wait" {
    const harness_catalog = @import("../harness/catalog.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    const bash_spec = harness_catalog.tool_of(.bash);
    const specs = [_]Tool{.{
        .name = bash_spec.name,
        .description = bash_spec.description,
        .schema_json = bash_spec.schema_json,
        .effect = .process,
        .strict = true,
    }};
    try testing.expect(try parser.parse("run{job='b1', wait=true}", .{}));
    try testing.expectEqual(@as(?[]const u8, null), try check(arena, &parser.ast, &specs));

    try testing.expect(try parser.parse("run{job='b1', wait=30}", .{}));
    try testing.expectEqual(@as(?[]const u8, null), try check(arena, &parser.ast, &specs));

    try testing.expect(try parser.parse("run{job='b1', wait={}}", .{}));
    const bad = (try check(arena, &parser.ast, &specs)) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad, "wait must be") != null);
}
test "codemode static check: bare read, grep, and edit accept table list for path and grep pattern" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    const ok_calls = [_][]const u8{
        "read{path={'a.zig', 'b.zig'}, lines={1, 20}}",
        "grep{pattern='foo', path={'src/a', 'src/b'}, kinds={'code'}}",
        "grep{pattern={'foo', 'bar'}, path={'src/a', 'src/b'}}:agg('path', {n='count'})",
        "edit{path={'a.zig', 'b.zig'}, find='old', with='new'}",
    };
    for (ok_calls) |call| {
        try testing.expectEqual(
            @as(?[]const u8, null),
            try check_bare_source(arena, &parser, call),
        );
    }
}
test "codemode static check: row-polymorphic schema checker catches bad cols, ops, and types" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    // Valid pipelines pass cleanly (including local propagation, pick, agg, joins, named grep captures).
    const valid = [_][]const u8{
        "local f = files{path='.'}; return f:filter({ext='zig', lines={between={10, 500}}}):agg('ext', {n='count', b='sum(bytes)'}, '-b')",
        "local c = symbols{path='src', kind='calls'}; " ++
            "return c:filter({test_block=false}):top('callee', 15)",
        "local d = symbols{path='src'}; local c = symbols{path='src', kind='calls'}; return d:anti_join(c, 'name', 'leaf')",
        "return files{path='.'}:pick({'path','bytes'}):sort_by('-bytes')",
        "return files{path='.'}:map('path'):filter({contains='.zig'})",
        "return grep{pattern='(?<sym>\\\\w+)', path='src'}:filter({sym='foo'})",
        "local f = files{path='.'}; f = {}; return f:filter({anything=1})",
        "return try(files{path='.'}:filter({nonexistent=1}))",
        // A column that the script defines is not the removed one, also in a callback.
        "return symbols{path='src'}" ++
            ":extend{in_test=function(r) return r.path:contains('_test.') end}" ++
            ":where(function(r) return not r.in_test end)",
        "return symbols{path='src'}:select{'path', pub=function(r) return r.line > 1 end}" ++
            ":where(function(r) return r.pub end)",
    };
    for (valid) |src| {
        try testing.expectEqual(@as(?[]const u8, null), try check_bare_source(arena, &parser, src));
    }

    // Invalid pipelines are caught before I/O with helpful column/op/type diagnostics.
    const bad_col = (try check_bare_source(arena, &parser, "return symbols{path='src', kind='calls'}:filter({caller='foo'})")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_col, "did you mean \"enclosing\"") != null);

    for ([_][]const u8{
        "return symbols{path='src'}:where{in_test=false}",
        "return symbols{path='src'}:where(function(r) return not r.in_test end)",
        "return symbols{path='src'}:select{'path', t=function(r) return r.in_test end}",
        "return symbols{path='src'}:extend{x=1}:where(function(r) return not r.in_test end)",
    }) |src| {
        const removed = (try check_bare_source(arena, &parser, src)) orelse
            return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, removed, "in_test is not a column.") != null);
        try testing.expect(std.mem.find(u8, removed, "where{test_block=false}") != null);
    }

    const bad_agg_col = (try check_bare_source(arena, &parser, "return files{path='.'}:agg({n='count', x='sum(loc)'})")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_agg_col, "did you mean \"lines\"") != null);

    const bad_sum_type = (try check_bare_source(arena, &parser, "return files{path='.'}:sum('path')")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_sum_type, "expected numeric") != null);

    const bad_pick = (try check_bare_source(arena, &parser, "return files{path='.'}:pick({'path','bytes'}):sort_by('-lines')")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_pick, "unknown column \"lines\"") != null);

    const bad_agg_ord = (try check_bare_source(arena, &parser, "return files{path='.'}:agg('ext', {n='count'}, '-bytes')")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_agg_ord, "unknown column \"bytes\"") != null);

    const bad_op = (try check_bare_source(arena, &parser, "return files{path='.'}:filter({lines={greater_than=100}})")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_op, "did you mean \"gt\"") != null);

    const bad_val_type = (try check_bare_source(arena, &parser, "return files{path='.'}:filter({lines={gt='100'}})")) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, bad_val_type, "expects a number, got string") != null);
}

test "codemode static check: a key given twice in one table of a method call names the list form" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "[string \"codemode\"]:2:3: where: duplicate key not_contains in one table: Lua keeps " ++
            "only its last value; give the values as one list: not_contains={\"test\",\"Test\"}",
        (try check_source(
            arena,
            &parser,
            "local q = {}\nq:where{path={not_contains='test', not_contains='Test'}}",
        )).?,
    );
    // The list form, distinct keys and a key given again in another table pass.
    try testing.expectEqual(@as(?[]const u8, null), try check_source(
        arena,
        &parser,
        "local q = {}\nq:where{path={not_contains={'test','Test'}}, name={prefix='a'}, " ++
            "kind={prefix='b'}}",
    ));
    // The expression of try(expr) is checked when it runs.
    try testing.expectEqual(@as(?[]const u8, null), try check_source(
        arena,
        &parser,
        "local q = {}\nlocal r = try(q:where{a=1, a=2})",
    ));
}
