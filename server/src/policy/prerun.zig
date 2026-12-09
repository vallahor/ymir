//! The codemode pre-run check. Before the first statement runs, every call whose argument is
//! a table of literals (strings, numbers, booleans, nested literal tables, folded `..` of
//! strings, locals bound to a literal) is checked, in loops, branches and functions too: the
//! parse holds every call node, so the list comes from the parse that runs the script. A deny
//! refuses the whole script: no half-done effects, and
//! the text names every refused call and each distinct rule once, so one rewrite fixes them
//! all. An ask does not refuse, in a subagent too: the call asks when it runs. A hard lock on
//! a write or an edit refuses that call when it runs. A computed
//! argument is checked when its call runs; the per-call check stays as the backstop.

const std = @import("std");
const assert = std.debug.assert;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const codec = @import("../wire/codec.zig");
const check_module = @import("check.zig");
const audit = @import("audit.zig");
const action = @import("action.zig");
const section = @import("section.zig");
const Document = @import("../wire/document.zig");
const subagent_module = @import("../subagent/subagent.zig");
const git_ops = @import("../git/ops.zig");
const forge_helpers = @import("../codemode/forge_helpers.zig");
const Policy = check_module.Policy;

pub const Error = std.mem.Allocator.Error;

/// The refused calls that the text names; the rest are counted.
pub const CALLS_SHOWN: u32 = 5;
/// The deepest literal table that is read; deeper is a computed argument.
pub const TABLE_DEPTH_MAX: u32 = 8;
/// The most literal calls that are checked.
pub const CALLS_MAX: u32 = 4096;
/// The most elements joined from a literal `run{argv={...}}` array.
pub const RUN_ARGV_MAX: usize = 256;

pub const REFUSED = "Refused before the script ran (no call ran):";

pub const LiteralCall = struct {
    /// `write` for `tools.write{...}` or bare `write{...}`; `bash` for `run{...}`;
    /// the helper name for a helper.
    name: []const u8,
    /// `tools.NAME` or a bare global alias of a native tool; else a helper.
    native: bool,
    /// The argument table as JSON.
    args: []const u8,
    line: i32,
    /// True when invoked as a bare top-level global (`read{...}`, `run{...}`).
    bare: bool = false,
    /// Original callee name when it aliases another policy tool (e.g. `"run"` -> `"bash"`).
    display_name: ?[]const u8 = null,
};

/// Every call of the parse whose single argument is a literal table.
pub fn literal_calls(arena: std.mem.Allocator, ast: *const Ast) Error![]const LiteralCall {
    return literal_calls_from(arena, ast, 0);
}

/// `literal_calls` of the nodes from `first` (the held statements of a streamed run).
pub fn literal_calls_from(
    arena: std.mem.Allocator,
    ast: *const Ast,
    first: u32,
) Error![]const LiteralCall {
    var out: std.ArrayList(LiteralCall) = .empty;
    const kinds = ast.nodes.items(.kind);
    for (kinds[first..], first..) |kind, index| {
        if (kind != .call) continue;
        if (out.items.len >= CALLS_MAX) break;
        const node = ast.full(@intCast(index));
        const callee = callee_name(ast, node.a) orelse continue;
        const args = ast.span_ids(node.list);
        const literal_json: ?[]const u8 = blk: {
            if (args.len != 1 or ast.nodes.items(.kind)[args[0]] != .table) break :blk null;
            var json: std.Io.Writer.Allocating = .init(arena);
            const literal = write_literal(ast, arena, &json.writer, args[0], 0) catch |err|
                switch (err) {
                    error.LiteralDepthLimit => break :blk null,
                    error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
                };
            if (!literal) break :blk null;
            break :blk json.written();
        };
        // Non-literal args on fail-closed helpers (subagent.cleanup) emit "{}" so
        // destructive actions are still checked before the script runs.
        var args_json = literal_json orelse if (callee.fail_closed_args) "{}" else continue;
        if (callee.injected_role) |role| {
            var parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                args_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (parsed != .object) continue;
            if (parsed.object.get("inline")) |inline_val| {
                if (inline_val == .bool and inline_val.bool) continue;
            }
            try parsed.object.put(arena, "role", .{ .string = role });
            args_json = try std.json.Stringify.valueAlloc(arena, parsed, .{});
        }
        if (callee.injected_action) |verb| {
            var parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                args_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (parsed != .object) continue;
            try parsed.object.put(arena, "action", .{ .string = @tagName(verb) });
            args_json = try std.json.Stringify.valueAlloc(arena, parsed, .{});
        }
        if (callee.normalize_run_args) {
            args_json = try normalize_run_args_json(arena, args_json);
        }
        if (callee.injected_git_verb) |verb| {
            var parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                args_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (parsed != .object) continue;
            try parsed.object.put(arena, "verb", .{ .string = verb.name() });
            args_json = try std.json.Stringify.valueAlloc(arena, parsed, .{});
        }
        if (callee.injected_command) |cmd| {
            args_json = try std.json.Stringify.valueAlloc(
                arena,
                .{ .command = cmd },
                .{},
            );
        }
        try out.append(arena, .{
            .name = callee.name,
            .native = callee.native,
            .args = args_json,
            .line = node.line,
            .bare = callee.bare,
            .display_name = callee.display_name,
        });
    }
    return out.items;
}

pub const Callee = struct {
    name: []const u8,
    native: bool,
    bare: bool = false,
    display_name: ?[]const u8 = null,
    normalize_run_args: bool = false,
    injected_role: ?[]const u8 = null,
    /// `workflow.<verb>`: the action the helper sends in its arguments.
    injected_action: ?WorkflowVerb = null,
    /// `git.<verb>`: the typed git verb sent to `git_op` policy check.
    injected_git_verb: ?git_ops.Verb = null,
    /// `pr.<verb>` / `issue.<verb>`: synthetic exec command checked against `bash` policy.
    injected_command: ?[]const u8 = null,
    /// Emit `{}` when arguments are non-literal so destructive defaults fail closed.
    fail_closed_args: bool = false,
};

const TableKind = enum { tools, subagent, agent, workflow, git, pr, issue };

fn pr_policy_command(verb: forge_helpers.PrVerb) ?[]const u8 {
    return switch (verb) {
        .get,
        .list,
        .search,
        .diff,
        .files,
        .checks,
        .comments,
        .review_comments,
        => null,
        .create => "gh pr create",
        .edit => "gh pr edit",
        .close => "gh pr close",
        .reopen => "gh pr reopen",
        .merge => "gh pr merge",
        .comment => "gh pr comment",
        .reply => "gh pr reply",
        .edit_comment => "gh pr edit-comment",
        .review => "gh pr review",
    };
}

fn pr_display_name(verb: forge_helpers.PrVerb) []const u8 {
    return switch (verb) {
        .get => "pr.get",
        .list => "pr.list",
        .search => "pr.search",
        .create => "pr.create",
        .edit => "pr.edit",
        .close => "pr.close",
        .reopen => "pr.reopen",
        .merge => "pr.merge",
        .diff => "pr.diff",
        .files => "pr.files",
        .checks => "pr.checks",
        .comments => "pr.comments",
        .comment => "pr.comment",
        .review_comments => "pr.review_comments",
        .reply => "pr.reply",
        .edit_comment => "pr.edit_comment",
        .review => "pr.review",
    };
}

fn issue_policy_command(verb: forge_helpers.IssueVerb) ?[]const u8 {
    return switch (verb) {
        .get, .list, .search, .comments => null,
        .create => "gh issue create",
        .edit => "gh issue edit",
        .close => "gh issue close",
        .reopen => "gh issue reopen",
        .comment => "gh issue comment",
        .edit_comment => "gh issue edit-comment",
    };
}

fn issue_display_name(verb: forge_helpers.IssueVerb) []const u8 {
    return switch (verb) {
        .get => "issue.get",
        .list => "issue.list",
        .search => "issue.search",
        .create => "issue.create",
        .edit => "issue.edit",
        .close => "issue.close",
        .reopen => "issue.reopen",
        .comments => "issue.comments",
        .comment => "issue.comment",
        .edit_comment => "issue.edit_comment",
    };
}
const WorkflowVerb = @import("../workflow/root.zig").WorkflowAction;
const AgentVerb = enum { summarize, orchestrator, oracle, status };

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

    fn policy_tool(self: BareTool) []const u8 {
        return switch (self) {
            .run => "bash",
            else => @tagName(self),
        };
    }
};

/// `tools.NAME`, `subagent.<start-verb>`, `agent.<verb>`, `workflow.<verb>`, a bare native tool
/// (`read`, `run`, ...), or a global helper `NAME`.
pub fn callee_name(ast: *const Ast, id: u32) ?Callee {
    const node = ast.full(id);
    switch (node.kind) {
        .global => {
            const global_name = ast.name_text(node.name);
            if (std.meta.stringToEnum(BareTool, global_name)) |bare_tool| {
                return .{
                    .name = bare_tool.policy_tool(),
                    .native = true,
                    .bare = true,
                    .display_name = if (bare_tool == .run) "run" else null,
                    .normalize_run_args = bare_tool == .run,
                };
            }
            return .{ .name = global_name, .native = false };
        },
        .index => {
            if (node.v == 0) return null;
            const table = ast.full(node.a);
            if (table.kind != .global) return null;
            const table_kind = std.meta.stringToEnum(
                TableKind,
                ast.name_text(table.name),
            ) orelse return null;
            const field = ast.str_text(@intCast(node.v));
            return switch (table_kind) {
                .tools => if (std.meta.stringToEnum(BareTool, field) == .run) .{
                    .name = "bash",
                    .native = true,
                    .display_name = "run",
                    .normalize_run_args = true,
                } else .{ .name = field, .native = true },
                .subagent => blk: {
                    const verb = std.meta.stringToEnum(subagent_module.Verb, field) orelse
                        return null;
                    if (verb.start_role()) |role| {
                        break :blk .{
                            .name = "subagent",
                            .native = false,
                            .injected_role = @tagName(role),
                        };
                    }
                    break :blk switch (verb) {
                        .cancel => .{ .name = "subagent_cancel", .native = false },
                        .handoff => .{ .name = "subagent_handoff", .native = false },
                        .cleanup => .{
                            .name = "subagent_cleanup",
                            .native = false,
                            .fail_closed_args = true,
                        },
                        else => return null,
                    };
                },
                .agent => blk: {
                    const verb = std.meta.stringToEnum(AgentVerb, field) orelse return null;
                    break :blk switch (verb) {
                        .summarize => .{
                            .name = "subagent",
                            .native = false,
                            .injected_role = "reviewer",
                        },
                        .orchestrator => .{
                            .name = "subagent",
                            .native = false,
                            .injected_role = "orchestrator",
                        },
                        // agent.oracle is the consult tool: the gate checks the same call.
                        .oracle => .{ .name = "consult", .native = true },
                        // agent.status reads; it starts nothing.
                        .status => return null,
                    };
                },
                // C18: every workflow verb spawns a workflow run, an inline one too.
                .workflow => .{
                    .name = "workflow",
                    .native = false,
                    .injected_action = std.meta.stringToEnum(WorkflowVerb, field) orelse
                        return null,
                },
                .git => blk: {
                    const verb = std.meta.stringToEnum(git_ops.Verb, field) orelse return null;
                    break :blk .{
                        .name = "git_op",
                        .native = false,
                        .injected_git_verb = verb,
                        .fail_closed_args = verb.might_mutate(),
                    };
                },
                .pr => blk: {
                    const verb = std.meta.stringToEnum(forge_helpers.PrVerb, field) orelse
                        return null;
                    const cmd = pr_policy_command(verb) orelse return null;
                    break :blk .{
                        .name = "bash",
                        .native = true,
                        .bare = true,
                        .display_name = pr_display_name(verb),
                        .injected_command = cmd,
                        .fail_closed_args = true,
                    };
                },
                .issue => blk: {
                    const verb = std.meta.stringToEnum(forge_helpers.IssueVerb, field) orelse
                        return null;
                    const cmd = issue_policy_command(verb) orelse return null;
                    break :blk .{
                        .name = "bash",
                        .native = true,
                        .bare = true,
                        .display_name = issue_display_name(verb),
                        .injected_command = cmd,
                        .fail_closed_args = true,
                    };
                },
            };
        },
        else => return null,
    }
}

const LiteralError = std.Io.Writer.Error || error{ LiteralDepthLimit, OutOfMemory };

/// Writes the literal value at `id` as JSON; false: it is not a literal.
fn write_literal(
    ast: *const Ast,
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    id: u32,
    depth: u32,
) LiteralError!bool {
    // At most ten frames of scalar and slice locals fit on the normal thread stack.
    if (depth > TABLE_DEPTH_MAX) return error.LiteralDepthLimit;
    const node = ast.full(id);
    switch (node.kind) {
        .string => try codec.write_string(w, ast.str_text(@intCast(node.v))),
        .int => try w.print("{d}", .{@as(i64, @bitCast(node.v))}),
        .float => {
            const value: f64 = @bitCast(node.v);
            if (!std.math.isFinite(value)) return false;
            try w.print("{d}", .{value});
        },
        .true => try w.writeAll("true"),
        .false => try w.writeAll("false"),
        .nil => try w.writeAll("null"),
        .local => {
            const variable = ast.vars.items[@intCast(node.v)];
            if (variable.flags.assigned or variable.value == 0) return false;
            const value_kind = ast.nodes.items(.kind)[variable.value];
            if (value_kind == .table or value_kind == .local) return false;
            return write_literal(ast, arena, w, variable.value, depth + 1);
        },
        .binary => {
            const text = try concat_text(ast, arena, id, depth) orelse return false;
            try codec.write_string(w, text);
        },
        .table => {
            const values = ast.span_ids(node.list);
            const keys = ast.span_ids(node.list2);
            // The tool's argument envelope is an object. Values in it keep their Lua shape.
            if (depth == 0 and values.len == 0) {
                try w.writeAll("{}");
                return true;
            }
            var positional = true;
            for (keys) |key| {
                if (key != 0) positional = false;
            }
            if (positional) {
                try w.writeByte('[');
                for (values, 0..) |value, i| {
                    if (i > 0) try w.writeByte(',');
                    if (!try write_literal(ast, arena, w, value, depth + 1)) return false;
                }
                try w.writeByte(']');
                return true;
            }
            try w.writeByte('{');
            for (values, keys, 0..) |value, key, i| {
                if (key == 0) return false;
                const key_node = ast.full(key);
                if (key_node.kind != .string) return false;
                if (i > 0) try w.writeByte(',');
                try codec.write_string(w, ast.str_text(@intCast(key_node.v)));
                try w.writeByte(':');
                if (!try write_literal(ast, arena, w, value, depth + 1)) return false;
            }
            try w.writeByte('}');
        },
        else => return false,
    }
    return true;
}

/// The text of a `..` of strings and of locals bound to one (the parser folds only two
/// string constants); null: a computed value, checked when its call runs.
fn concat_text(
    ast: *const Ast,
    arena: std.mem.Allocator,
    id: u32,
    depth: u32,
) LiteralError!?[]const u8 {
    if (depth > TABLE_DEPTH_MAX) return error.LiteralDepthLimit;
    const node = ast.full(id);
    switch (node.kind) {
        .string => return ast.str_text(@intCast(node.v)),
        .local => {
            const variable = ast.vars.items[@intCast(node.v)];
            if (variable.flags.assigned or variable.value == 0) return null;
            if (ast.nodes.items(.kind)[variable.value] == .local) return null;
            return concat_text(ast, arena, variable.value, depth + 1);
        },
        .binary => {
            if (node.op != .concat) return null;
            const left = try concat_text(ast, arena, node.a, depth + 1) orelse return null;
            const right = try concat_text(ast, arena, node.b, depth + 1) orelse return null;
            return try std.mem.concat(arena, u8, &.{ left, right });
        },
        else => return null,
    }
}

/// Helpers that make no policy action of their own; the rest map to a tool.
const HELPER_TOOLS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "subagent", "subagent" },
    .{ "subagent_cancel", "subagent_cancel" },
    .{ "subagent_handoff", "subagent_handoff" },
    .{ "subagent_cleanup", "subagent_cleanup" },
    .{ "plan", "plan" },
    .{ "msg", "msg" },
    .{ "consult", "consult" },
    .{ "done", "done" },
    .{ "decision", "decision" },
    .{ "decide", "decide" },
    .{ "git", "git_state" },
    .{ "git_data", "git_state" },
    .{ "git_op", "git_op" },
    .{ "replace_all", "replace_all" },
    .{ "lsp", "lsp" },
    .{ "workflow", "workflow" },
});

/// The tool a literal call makes; null: a helper with no policy action.
pub fn tool_of(call: LiteralCall) ?[]const u8 {
    if (call.native) return call.name;
    return HELPER_TOOLS.get(call.name);
}

pub const Refused = struct {
    call: check_module.Call,
    outcome: check_module.Outcome,
};

pub const Prerun = struct {
    /// Empty: the script may run.
    text: []const u8 = "",
    refused: []const Refused = &.{},
};

/// The session's guide lines: the first refusal by a rule adds one (`section.Guide`).
pub const Guided = struct {
    guide: *section.Guide,
    subagent: bool,
    on: bool,
};

/// Checks every literal call. `call_id` is the script's call: each refused call's audit row
/// carries it. The text names each refused call, then for each call its deny's text and the
/// rest of its chain: each other deny rule and each asked action. A rule that an earlier
/// call named is not named again. `guided`: the guide line after a rule's first refusal.
pub fn prerun(
    arena: std.mem.Allocator,
    io: std.Io,
    policy: *const Policy,
    calls: []const LiteralCall,
    session: check_module.Session,
    resolver: check_module.Resolver,
    grants: check_module.Grants,
    runs: check_module.Runs,
    call_id: []const u8,
    guided: ?Guided,
) Error!Prerun {
    var refused: std.ArrayList(Refused) = .empty;
    var shown: std.ArrayList(u8) = .empty;
    var rules: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (calls) |literal| {
        const tool = tool_of(literal) orelse continue;
        const call: check_module.Call = .{
            .tool = tool,
            .args = literal.args,
            .id = call_id,
            .runs = runs,
            .helper = !literal.native,
        };
        // The same entry as the per-call gate: the inline-code refusal comes first.
        var outcome =
            try check_module.check_call(arena, io, policy, call, session, resolver, grants);
        // An ask, a subagent's too, waits for its answer when the call runs.
        if (outcome.verdict.decision != .deny) continue;
        if (locked_at_run(literal, outcome.verdict)) {
            // The hard lock refuses the call when it runs. A policy layer's deny refuses the
            // script now, with that rule's text and audit row.
            outcome = try check_module.check_layers(arena, policy, call, session, resolver, grants);
            if (!layer_denies(outcome.verdict)) continue;
        }
        try refused.append(arena, .{ .call = call, .outcome = outcome });
        if (refused.items.len <= CALLS_SHOWN) {
            if (refused.items.len > 1) try shown.appendSlice(arena, ", ");
            try shown.appendSlice(arena, try call_text(arena, literal, tool));
        }
        if (outcome.verdict.layer == .inline_code) {
            // Its text names what to use instead.
            try name_once(arena, &seen, &rules, outcome.text, outcome.text);
            continue;
        }
        // A refusal before any rule (a hard lock, an unknown tool) has no verdicts.
        if (outcome.verdicts.len == 0) {
            try name_rule(arena, &seen, &rules, outcome.verdict);
            continue;
        }
        try name_call(arena, &seen, &rules, &outcome, guided);
    }
    const count = refused.items.len;
    if (count == 0) return .{};
    if (count > CALLS_SHOWN) try shown.print(arena, " and {d} more", .{count - CALLS_SHOWN});
    const text = if (count == 1)
        try arena.print("{s} its {s} call.{s}", .{ REFUSED, shown.items, rules.items })
    else
        try arena.print(
            "{s} its {d} refused calls: {s}.{s}",
            .{ REFUSED, count, shown.items, rules.items },
        );
    return .{ .text = text, .refused = refused.items };
}

/// The tools whose hard lock refuses only the locked call, when it runs: the script's other
/// calls run and the rest of the script goes on, as on the per-call gate.
const LockedAtRun = enum { write, edit };

/// A literal write or edit that a hard lock refuses (a floor verdict that names a lock).
fn locked_at_run(literal: LiteralCall, verdict: check_module.Verdict) bool {
    assert(verdict.decision == .deny);
    if (!literal.native) return false;
    const tool = std.meta.stringToEnum(LockedAtRun, literal.name) orelse return false;
    switch (tool) {
        .write, .edit => return verdict.layer == .floor and verdict.lock.len > 0,
    }
}

/// A deny by a policy layer (a settings layer or the subagent chain): not a floor rule, the
/// mode or the role.
fn layer_denies(verdict: check_module.Verdict) bool {
    if (verdict.decision != .deny) return false;
    return switch (verdict.layer) {
        .global, .project_shared, .project_local, .session, .subagent_chain => true,
        .floor, .role, .mode, .inline_code => false,
    };
}

/// Normalizes `run{cmd=...}` or `run{argv={...}}` into a `"command"` field so `check.zig`
/// applies the exact same bash policy rules, hard locks, and inline-code checks.
fn normalize_run_args_json(arena: std.mem.Allocator, args_json: []const u8) Error![]const u8 {
    var parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return args_json,
    };
    if (parsed != .object) return args_json;
    if (parsed.object.get("command")) |cmd| {
        if (cmd == .string) return args_json;
    }
    if (parsed.object.get("cmd")) |cmd| {
        if (cmd == .string) {
            try parsed.object.put(arena, "command", .{ .string = cmd.string });
            return std.json.Stringify.valueAlloc(arena, parsed, .{});
        }
    }
    if (parsed.object.get("argv")) |argv_val| {
        if (argv_val == .array and argv_val.array.items.len > 0 and
            argv_val.array.items.len <= RUN_ARGV_MAX)
        {
            const joined = try join_argv_command(arena, argv_val.array.items) orelse
                return args_json;
            try parsed.object.put(arena, "command", .{ .string = joined });
            return std.json.Stringify.valueAlloc(arena, parsed, .{});
        }
    }
    return args_json;
}

/// Joins literal JSON string elements of `argv` into a POSIX-quoted command string for policy
/// inspection. Returns null if any element is not a string.
fn join_argv_command(
    arena: std.mem.Allocator,
    items: []const std.json.Value,
) Error!?[]const u8 {
    assert(items.len > 0 and items.len <= RUN_ARGV_MAX);
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, i| {
        if (item != .string) return null;
        if (i > 0) try out.append(arena, ' ');
        const word = item.string;
        if (needs_posix_quote(word)) {
            try out.append(arena, '\'');
            for (word) |c| {
                if (c == '\'') {
                    try out.appendSlice(arena, "'\\''");
                } else {
                    try out.append(arena, c);
                }
            }
            try out.append(arena, '\'');
        } else {
            try out.appendSlice(arena, word);
        }
    }
    return out.items;
}

fn needs_posix_quote(word: []const u8) bool {
    if (word.len == 0) return true;
    for (word) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        switch (c) {
            '_', '.', '/', '-', ':', '+', '=', '@', '%' => {},
            else => return true,
        }
    }
    return false;
}

/// `tools.bash{...} (bash git push)` or `run{...} (bash git push)`: the call, then its tool and
/// its command or path.
fn call_text(arena: std.mem.Allocator, literal: LiteralCall, tool: []const u8) Error![]const u8 {
    const prefix = if (literal.native and !literal.bare) "tools." else "";
    const display = literal.display_name orelse literal.name;
    const what = try argument_text(arena, literal.args);
    if (what.len == 0) return arena.print("{s}{s}{{...}}", .{ prefix, display });
    return arena.print("{s}{s}{{...}} ({s} {s})", .{ prefix, display, tool, what });
}

/// The `command` argument, else the `cmd` or `path` argument, else empty.
fn argument_text(arena: std.mem.Allocator, args: []const u8) Error![]const u8 {
    var document = Document.parse(arena, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    const root: Document.Index = @fromBackingInt(0);
    if (document.tag(root) != .object) return "";
    for ([_][]const u8{ "command", "cmd", "path" }) |name| {
        const value = document.find(root, name) orelse continue;
        if (document.tag(value) != .string) continue;
        const text = document.string(value);
        if (text.len > 0) return text;
    }
    return "";
}

/// `layer\x00rule`: one rule of one layer.
fn rule_key(arena: std.mem.Allocator, verdict: check_module.Verdict) Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ action.layer_name(verdict.layer), "\x00", verdict.rule });
}

/// One refused call by the rules: its deny's text unless an earlier call named that rule,
/// then the rest of its chain; the guide line after a rule's first refusal.
fn name_call(
    arena: std.mem.Allocator,
    seen: *std.ArrayList([]const u8),
    rules: *std.ArrayList(u8),
    outcome: *const check_module.Outcome,
    guided: ?Guided,
) Error!void {
    const verdict = outcome.verdict;
    assert(verdict.decision == .deny);
    assert(outcome.verdicts.len == outcome.actions.len);
    const key = try rule_key(arena, verdict);
    const first = !seen_before(seen.items, key);
    if (first) {
        try seen.append(arena, key);
        try rules.append(arena, ' ');
        try rules.appendSlice(arena, try check_module.deny_text(arena, verdict));
    }
    try chain_rest(arena, seen, rules, outcome);
    if (!first) return;
    const session_guide = guided orelse return;
    // A hard lock and a mode keep their own text, as in the per-call gate.
    if (verdict.rule.len == 0 or verdict.lock.len > 0 or verdict.layer == .mode) return;
    const line = session_guide.guide.line(key, session_guide.subagent, session_guide.on) orelse
        return;
    try rules.append(arena, '\n');
    try rules.appendSlice(arena, line);
}

/// The rest of a refused call's chain: each deny rule no text named yet, then each asked
/// action. A single action has no rest. A mode's verdict has no rule to name.
fn chain_rest(
    arena: std.mem.Allocator,
    seen: *std.ArrayList([]const u8),
    rules: *std.ArrayList(u8),
    outcome: *const check_module.Outcome,
) Error!void {
    if (outcome.actions.len < 2) return;
    assert(outcome.actions.len <= check_module.CALL_ACTIONS_MAX);
    var asks: std.ArrayList(u8) = .empty;
    for (outcome.verdicts, outcome.actions) |verdict, item| {
        if (verdict.layer == .mode) continue;
        switch (verdict.decision) {
            .allow => {},
            .deny => {
                const key = try rule_key(arena, verdict);
                if (seen_before(seen.items, key)) continue;
                try seen.append(arena, key);
                try rules.append(arena, ' ');
                try rules.appendSlice(arena, try check_module.deny_text(arena, verdict));
            },
            .ask => try asks.print(
                arena,
                " The {s} policy also asks before {s} {s} (rule \"{s}\").",
                .{
                    action.layer_name(verdict.layer),
                    action.kind_word(item.kind),
                    item.target,
                    verdict.rule,
                },
            ),
        }
    }
    try rules.appendSlice(arena, asks.items);
}

/// Adds the rule's text unless an earlier refused action named the same rule.
fn name_rule(
    arena: std.mem.Allocator,
    seen: *std.ArrayList([]const u8),
    rules: *std.ArrayList(u8),
    verdict: check_module.Verdict,
) Error!void {
    assert(verdict.decision != .allow);
    try name_once(arena, seen, rules, verdict.rule, try check_module.deny_text(arena, verdict));
}

fn seen_before(seen: []const []const u8, key: []const u8) bool {
    for (seen) |item| {
        if (std.mem.eql(u8, item, key)) return true;
    }
    return false;
}

/// Adds `text` unless an earlier refusal named `key`.
fn name_once(
    arena: std.mem.Allocator,
    seen: *std.ArrayList([]const u8),
    rules: *std.ArrayList(u8),
    key: []const u8,
    text: []const u8,
) Error!void {
    if (seen_before(seen.items, key)) return;
    try seen.append(arena, key);
    try rules.append(arena, ' ');
    try rules.appendSlice(arena, text);
}

/// The audit rows of a refusal: one per refused call, under the script's call id.
pub fn write_audit(
    db: @import("../store/sqlite.zig").Db,
    arena: std.mem.Allocator,
    result: *const Prerun,
    at_ms: i64,
    run: []const u8,
) Error!u32 {
    var written: u32 = 0;
    for (result.refused) |item| {
        const row = (try check_module.audit_row(
            item.call,
            &item.outcome,
            at_ms,
            run,
            arena,
        )) orelse continue;
        _ = audit.write(db, row) catch continue;
        written += 1;
    }
    return written;
}

const testing = std.testing;
const Parser = @import("../lua/parser.zig");

test "policy_prerun: every refused literal call, named at once, rules once" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\local p = "docs/a.md"
        \\tools.read{path="src/a.zig"}
        \\for i = 1, 3 do
        \\  tools.write{path=p, content="x" .. "y"}
        \\end
        \\local function f() tools.edit{path="docs/b.md", oldText="a", newText="b"} end
        \\tools.write{path=compute(), content=""}
        \\msg{to="parent", text="hi"}
        \\tools.bash{command="git push", opts={1, 2}}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    // read, write (in the loop), edit (in the function), msg, bash; the computed write is left out.
    try testing.expectEqual(@as(usize, 5), calls.len);
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write docs/**\",\"why\":\"docs are generated\"}," ++
            "{\"ask\":\"exec git push *\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();
    const main =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqual(@as(usize, 2), main.refused.len);
    try testing.expect(std.mem.startsWith(u8, main.text, REFUSED));
    try testing.expect(std.mem.find(
        u8,
        main.text,
        "its 2 refused calls: tools.write{...} (write docs/a.md), tools.edit{...} (edit docs/b.md)",
    ) != null);
    // One rule, named once.
    const first = std.mem.find(u8, main.text, "docs are generated").?;
    try testing.expect(std.mem.find(u8, main.text[first + 1 ..], "docs are generated") == null);
    // A subagent's ask waits for its answer when the call runs: no pre-run refusal.
    const subagent = try prerun(
        arena.allocator(),
        testing.io,
        &policy,
        calls,
        .subagent,
        .{},
        .{},
        .{},
        "c1",
        null,
    );
    try testing.expectEqual(@as(usize, 2), subagent.refused.len);
    // No deny: the script runs.
    var open = try Policy.load(testing.allocator, &.{}, .{ .workspace = "/p" });
    defer open.deinit();
    const opened =
        try prerun(arena.allocator(), testing.io, &open, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqualStrings("", opened.text);
}

test "policy_prerun: a `..` with a local bound to a string is literal; a computed one is not" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\local w = "publish"
        \\tools.bash{command="npm " .. w}
        \\local v = string.lower("PUBLISH")
        \\tools.bash{command="npm " .. v}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(1, calls.len);
    try testing.expectEqualStrings("{\"command\":\"npm publish\"}", calls[0].args);
}

test "policy_prerun: empty tool arguments are an object; nested lists stay arrays" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expect(try parser.parse("git{}; git{paths={}}", .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(2, calls.len);
    try testing.expectEqualStrings("{}", calls[0].args);
    try testing.expectEqualStrings("{\"paths\":[]}", calls[1].args);
}

test "policy_prerun: keep the literal table depth boundary" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source = comptime source: {
        var table: []const u8 = "1";
        for (0..TABLE_DEPTH_MAX) |_| table = "{" ++ table ++ "}";
        break :source "tools.read" ++ table ++ "; tools.read{" ++ table ++ "}";
    };
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(1, calls.len);
    try testing.expectEqualStrings("read", calls[0].name);
}

test "policy_prerun: one audit row per refused call" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expect(try parser.parse(
        "tools.read{path='/h/.ssh/a'} tools.read{path='/h/.ssh/k'} tools.read{path='/p/ok'}",
        .{},
    ));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    var policy = try Policy.load(testing.allocator, &.{}, .{ .home = "/h", .workspace = "/p" });
    defer policy.deinit();
    const result = try prerun(
        arena.allocator(),
        testing.io,
        &policy,
        calls,
        .main,
        .{},
        .{},
        .{},
        "script-1",
        null,
    );
    var db = try @import("../store/sqlite.zig").Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    try testing.expectEqual(@as(u32, 2), try write_audit(db, arena.allocator(), &result, 7, ""));
    var statement = try db.prepare(
        "SELECT count(*) FROM policy_event WHERE call_id = 'script-1' AND layer = 'floor'",
    );
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 2), statement.column_int(0));
}

test "policy_prerun: a hard-locked write or edit is refused when it runs, not before" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.write{path='.git/approval-test', content='blocked'}
        \\tools.edit{path='.git/config', oldText='a', newText='b'}
        \\tools.read{path='/h/.ssh/k'}
        \\tools.write{path='docs/a.md', content=''}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(4, calls.len);
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write docs/**\"}]}"},
        .{ .home = "/h", .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    // The hard lock of a read and the user's deny still refuse before the run.
    try testing.expectEqual(2, result.refused.len);
    try testing.expectEqualStrings("read", result.refused[0].call.tool);
    try testing.expectEqualStrings("write", result.refused[1].call.tool);
    try testing.expect(std.mem.find(u8, result.text, "(write docs/a.md)") != null);
    try testing.expect(std.mem.find(u8, result.text, ".git") == null);
    // With no other refusal the script runs: the per-call gate refuses the locked call.
    const locked = try prerun(
        arena.allocator(),
        testing.io,
        &policy,
        calls[0..2],
        .main,
        .{},
        .{},
        .{},
        "c1",
        null,
    );
    try testing.expectEqualStrings("", locked.text);
    try testing.expectEqual(0, locked.refused.len);
}

test "policy_prerun: a policy deny on a hard-locked write or edit refuses before the run" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.read{path='README.md'}
        \\tools.write{path='.git/approval-test', content='x'}
        \\tools.edit{path='.git/config', oldText='bare', newText='x'}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(3, calls.len);
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write **\"}]}"},
        .{ .home = "/h", .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    // The policy's deny comes before the hard lock: no call runs, the text names the rule.
    try testing.expectEqualStrings(REFUSED ++ " its 2 refused calls: tools.write{...} " ++
        "(write .git/approval-test), tools.edit{...} (edit .git/config). " ++
        "Blocked by the global policy rule \"deny file.write **\".", result.text);
    try testing.expectEqual(2, result.refused.len);
    var db = try @import("../store/sqlite.zig").Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    try testing.expectEqual(2, try write_audit(db, arena.allocator(), &result, 7, ""));
    var rows = try db.prepare("SELECT call_id, tool, action, decision, rule, layer " ++
        "FROM policy_event ORDER BY id");
    defer rows.finalize();
    const files = [_][]const u8{ "approval-test", "config" };
    for ([_][]const u8{ "write", "edit" }, files) |tool, file| {
        try testing.expect(try rows.step());
        const action_text = try arena.allocator().print("file.write /p/.git/{s}", .{file});
        for ([_][]const u8{
            "c1", tool, action_text, "deny", "deny file.write **", "global",
        }, 0..) |expected, column| {
            try testing.expectEqualStrings(expected, rows.column_text(@intCast(column)));
        }
    }
    try testing.expect(!try rows.step());
}

test "policy_prerun: every refused call and every deny rule of a chain" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.bash{command="rm a; chmod 777 b"}
        \\tools.write{path="docs/a.md", content=""}
        \\tools.bash{command="rm c"}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    var policy = try Policy.load(testing.allocator, &.{"{\"rules\":[{\"deny\":\"exec rm *\"}," ++
        "{\"deny\":\"exec chmod *\"},{\"deny\":\"file.write docs/**\"}]}"}, .{ .workspace = "/p" });
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqual(@as(usize, 3), result.refused.len);
    try testing.expect(std.mem.find(
        u8,
        result.text,
        "its 3 refused calls: tools.bash{...}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        result.text,
        "tools.write{...} (write docs/a.md)",
    ) != null);
    try testing.expect(std.mem.find(u8, result.text, "rule \"deny exec chmod *\"") != null);
    try testing.expect(std.mem.find(u8, result.text, "rule \"deny file.write docs/**\"") != null);
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, result.text, "rule \"deny exec rm *\""),
    );
}

test "policy_prerun: subagent.code and agent.summarize refuse before earlier write" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.write{path="a.txt", content="b"}
        \\subagent.code{task="x", scout_skip="none"}
        \\agent.summarize{of="session"}
        \\subagent.code{task="inline", inline=true}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"spawn subagent *\"},{\"deny\":\"spawn reviewer *\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqual(@as(usize, 2), result.refused.len);
    try testing.expect(std.mem.find(u8, result.text, "deny spawn subagent *") != null);
    try testing.expect(std.mem.find(u8, result.text, "deny spawn reviewer *") != null);
}

test "policy_prerun: agent.orchestrator and agent.oracle refuse before earlier write" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.write{path="a.txt", content="b"}
        \\agent.orchestrator{goal="x", scout_skip="none"}
        \\agent.oracle{question="q"}
        \\agent.status{}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    // agent.status starts nothing: it is no call the policy checks.
    try testing.expectEqual(@as(usize, 3), calls.len);
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"spawn orchestrator *\"},{\"deny\":\"spawn consultant *\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqual(@as(usize, 2), result.refused.len);
    try testing.expect(std.mem.find(u8, result.text, "deny spawn orchestrator *") != null);
    try testing.expect(std.mem.find(u8, result.text, "deny spawn consultant *") != null);
}

test "policy_prerun: C18 workflow verbs spawn and refuse before earlier write and start" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.write{path="a.txt", content="b"}
        \\subagent.code{task="x", scout_skip="none"}
        \\workflow.start{code="return 1"}
        \\workflow.run{code="return 1", inline=true}
        \\workflow.resume{ref="w"}
        \\workflow.patch{run="w", code="return 2"}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(@as(usize, 6), calls.len);
    try testing.expectEqualStrings(
        "{\"code\":\"return 1\",\"inline\":true,\"action\":\"run\"}",
        calls[3].args,
    );
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"spawn workflow *\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    // The four workflow calls refuse; the script runs nothing, so the write and the start
    // before them never happen.
    try testing.expectEqual(@as(usize, 4), result.refused.len);
    for (result.refused) |refused| try testing.expectEqualStrings("workflow", refused.call.tool);
    try testing.expect(std.mem.startsWith(u8, result.text, REFUSED));
    try testing.expect(std.mem.find(u8, result.text, "deny spawn workflow *") != null);
}

test "policy_prerun: subagent cancel, handoff and cleanup refuse before write" {
    const StubRuns = struct {
        fn caller_model(_: ?*anyopaque, _: std.mem.Allocator) error{OutOfMemory}![]const u8 {
            return "p/caller";
        }
        fn worktree_default(_: ?*anyopaque, _: std.mem.Allocator) error{OutOfMemory}!bool {
            return false;
        }
        fn run(
            _: ?*anyopaque,
            _: std.mem.Allocator,
            name: []const u8,
        ) error{OutOfMemory}!?check_module.RunFacts {
            if (std.mem.eql(u8, name, "yw_ended")) return .{
                .id = "yw_ended",
                .role = .reviewer,
                .model = "p/claude-opus-4",
                .worktree = true,
                .state = .done,
                .child = true,
            };
            return null;
        }
        const vtable: check_module.Runs.VTable = .{
            .caller_model = caller_model,
            .worktree_default = worktree_default,
            .run = run,
        };
        fn runs() check_module.Runs {
            return .{ .vtable = &vtable };
        }
    };
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\tools.write{path="a.txt", content="b"}
        \\subagent.cancel{id="yw_1"}
        \\subagent.handoff{id="yw_ended", restart=true}
        \\subagent.handoff{id="yw_ended", model="p/claude-opus-4"}
        \\subagent.cleanup{ids={"yw_ended"}}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(@as(usize, 5), calls.len);
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"signal *\"}," ++
            "{\"deny\":\"spawn * model=*opus*\"}," ++
            "{\"deny\":\"git worktree.remove\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();
    const result = try prerun(
        arena.allocator(),
        testing.io,
        &policy,
        calls,
        .main,
        .{},
        .{},
        StubRuns.runs(),
        "c1",
        null,
    );
    try testing.expectEqual(@as(usize, 4), result.refused.len);
    try testing.expectEqualStrings("subagent_cancel", result.refused[0].call.tool);
    try testing.expectEqualStrings("subagent_handoff", result.refused[1].call.tool);
    try testing.expectEqualStrings("subagent_handoff", result.refused[2].call.tool);
    try testing.expectEqualStrings("subagent_cleanup", result.refused[3].call.tool);
    try testing.expect(std.mem.startsWith(u8, result.text, REFUSED));
    try testing.expect(std.mem.find(u8, result.text, "deny signal *") != null);
    try testing.expect(std.mem.find(u8, result.text, "deny spawn * model=*opus*") != null);
    try testing.expect(std.mem.find(u8, result.text, "deny git worktree.remove") != null);
}

test "policy_prerun: subagent.cleanup allows literal dry=true and fails closed on non-literal dry" {
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"git worktree.remove\"},{\"deny\":\"git branch.delete\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();

    // Literal dry=true previews and emits no destructive actions.
    {
        var parser: Parser = undefined;
        parser.init(testing.allocator);
        defer parser.deinit();
        const source =
            \\tools.write{path="a.txt", content="b"}
            \\subagent.cleanup{ids={"yw_a"}, dry=true}
        ;
        try testing.expect(try parser.parse(source, .{}));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const calls = try literal_calls(arena.allocator(), &parser.ast);
        const result = try prerun(
            arena.allocator(),
            testing.io,
            &policy,
            calls,
            .main,
            .{},
            .{},
            .{},
            "c1",
            null,
        );
        try testing.expectEqual(@as(usize, 0), result.refused.len);
        try testing.expectEqualStrings("", result.text);
    }

    // Non-literal dry=flag or non-table argument fails closed in prerun before earlier write.
    const non_literal_sources = [_][]const u8{
        \\tools.write{path="a.txt", content="b"}
        \\subagent.cleanup{ids={"yw_a"}, dry=flag}
        ,
        \\tools.write{path="a.txt", content="b"}
        \\local opts = {ids={"yw_a"}, dry=true}
        \\subagent.cleanup(opts)
        ,
    };
    for (non_literal_sources) |source| {
        var parser: Parser = undefined;
        parser.init(testing.allocator);
        defer parser.deinit();
        try testing.expect(try parser.parse(source, .{}));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const calls = try literal_calls(arena.allocator(), &parser.ast);
        const result = try prerun(
            arena.allocator(),
            testing.io,
            &policy,
            calls,
            .main,
            .{},
            .{},
            .{},
            "c1",
            null,
        );
        try testing.expectEqual(@as(usize, 1), result.refused.len);
        try testing.expectEqualStrings("subagent_cleanup", result.refused[0].call.tool);
        try testing.expectEqualStrings("{}", result.refused[0].call.args);
        try testing.expect(std.mem.startsWith(u8, result.text, REFUSED));
        try testing.expect(std.mem.find(u8, result.text, "deny git worktree.remove") != null);
    }
}

test "policy_prerun: bare globals hit the same policy checks and hard locks as tools.*" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\read{path="/h/.ssh/k"}
        \\grep{pattern="secret", path="/h/.ssh"}
        \\find{path="/h/.ssh"}
        \\ls{path="/h/.ssh"}
        \\scout{path="/h/.ssh"}
        \\lsp{path="/h/.ssh/a.zig"}
        \\write{path="docs/a.md", content="x"}
        \\edit{path="docs/b.md", oldText="a", newText="b"}
        \\skill{load="zig-lang"}
        \\ask_user{questions={}}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(@as(usize, 10), calls.len);
    for (calls) |c| {
        try testing.expect(c.native);
        try testing.expect(c.bare);
    }

    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write docs/**\",\"why\":\"docs are generated\"}]}"},
        .{ .home = "/h", .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    // 6 floor hard-lock reads + 2 policy-denied writes; skill and ask_user stay allowed.
    try testing.expectEqual(@as(usize, 8), result.refused.len);
    try testing.expect(std.mem.startsWith(u8, result.text, REFUSED));
    try testing.expect(std.mem.find(u8, result.text, "read{...} (read /h/.ssh/k)") != null);
    try testing.expect(std.mem.find(u8, result.text, "docs are generated") != null);
}

test "policy_prerun: bare write and edit share locked_at_run and layer deny behavior" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\write{path=".git/approval-test", content="blocked"}
        \\edit{path=".git/config", oldText="a", newText="b"}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(@as(usize, 2), calls.len);

    // Without a policy-layer deny, hard-locked bare write/edit defer to runtime (like tools.*).
    var open = try Policy.load(testing.allocator, &.{}, .{ .home = "/h", .workspace = "/p" });
    defer open.deinit();
    const deferred =
        try prerun(arena.allocator(), testing.io, &open, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqual(@as(usize, 0), deferred.refused.len);
    try testing.expectEqualStrings("", deferred.text);

    // With a policy-layer deny, bare write/edit refuse before the run.
    var denied_pol = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write **\"}]}"},
        .{ .home = "/h", .workspace = "/p" },
    );
    defer denied_pol.deinit();
    const refused = try prerun(
        arena.allocator(),
        testing.io,
        &denied_pol,
        calls,
        .main,
        .{},
        .{},
        .{},
        "c1",
        null,
    );
    try testing.expectEqual(@as(usize, 2), refused.refused.len);
    try testing.expectEqualStrings(
        REFUSED ++ " its 2 refused calls: write{...} (write .git/approval-test), " ++
            "edit{...} (edit .git/config). Blocked by the global policy rule " ++
            "\"deny file.write **\".",
        refused.text,
    );
}

test "policy_prerun: bare bash and run hit inline-code refusal and bash policy rules" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\bash{command="python3 -c 'print(1)'"}
        \\run{command="python3 -c 'print(2)'"}
        \\run{cmd="python3 -c 'print(3)'"}
        \\run{argv={"python3", "-c", "print(4)"}}
        \\run{cmd="git push origin main"}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(@as(usize, 5), calls.len);

    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"exec git push *\"}]}"},
        .{ .home = "/h", .workspace = "/p" },
    );
    defer policy.deinit();
    const result =
        try prerun(arena.allocator(), testing.io, &policy, calls, .main, .{}, .{}, .{}, "c1", null);
    try testing.expectEqual(@as(usize, 5), result.refused.len);
    for (result.refused[0..4]) |item| {
        try testing.expectEqualStrings("bash", item.call.tool);
        try testing.expectEqual(action.Layer.inline_code, item.outcome.verdict.layer);
    }
    try testing.expectEqualStrings("bash", result.refused[4].call.tool);
    try testing.expect(std.mem.find(u8, result.text, "run{...} (bash ") != null);
    try testing.expect(std.mem.find(u8, result.text, "deny exec git push *") != null);
}

test "policy_prerun: Lua local shadowing skips bare globals" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\local read = function(t) return t end
        \\local run = function(t) return t end
        \\read{path="/h/.ssh/k"}
        \\run{cmd="python3 -c 'print(1)'"}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    try testing.expectEqual(@as(usize, 0), calls.len);
}

test "policy_prerun: git.<verb> denies blocked mutations before the script runs" {
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"git commit\"},{\"deny\":\"git push.*\"}]}"},
        .{ .workspace = "/p" },
    );
    defer policy.deinit();

    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    const source =
        \\git.commit{message="blocked"}
        \\git.push{remote="origin", mode="force_with_lease"}
    ;
    try testing.expect(try parser.parse(source, .{}));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = try literal_calls(arena.allocator(), &parser.ast);
    const result = try prerun(
        arena.allocator(),
        testing.io,
        &policy,
        calls,
        .main,
        .{},
        .{},
        .{},
        "c1",
        null,
    );
    try testing.expectEqual(@as(usize, 2), result.refused.len);
    try testing.expectEqualStrings("git_op", result.refused[0].call.tool);
    try testing.expect(std.mem.startsWith(u8, result.text, REFUSED));
    try testing.expect(std.mem.find(u8, result.text, "deny git commit") != null);
}

test "policy_prerun: pr and issue reads pass while blocked forge mutations refuse before run" {
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"exec gh pr merge*\"},{\"deny\":\"exec gh issue close*\"}]}"},
        .{ .workspace = "/tmp/project" },
    );
    defer policy.deinit();

    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    // Read-only direct and sub-verb calls plus allowed mutations pass cleanly.
    {
        const source =
            \\local p = pr{number=88}
            \\local d = pr.diff{number=88}
            \\local i = issue{number=42}
            \\local c = issue.comments{number=42}
            \\pr.reply{number=88, comment_id=501, body="Fixed"}
            \\issue.create{title="Bug"}
        ;
        try testing.expect(try parser.parse(source, .{}));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const calls = try literal_calls(arena.allocator(), &parser.ast);
        const result = try prerun(
            arena.allocator(),
            testing.io,
            &policy,
            calls,
            .main,
            .{},
            .{},
            .{},
            "c1",
            null,
        );
        try testing.expectEqual(@as(usize, 0), result.refused.len);
        try testing.expectEqualStrings("", result.text);
    }

    // Blocked forge mutations refuse before the script runs.
    {
        const source =
            \\pr.merge{number=88, method="squash"}
            \\issue.close{number=42}
        ;
        try testing.expect(try parser.parse(source, .{}));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const calls = try literal_calls(arena.allocator(), &parser.ast);
        const result = try prerun(
            arena.allocator(),
            testing.io,
            &policy,
            calls,
            .main,
            .{},
            .{},
            .{},
            "c2",
            null,
        );
        try testing.expectEqual(@as(usize, 2), result.refused.len);
        try testing.expect(std.mem.startsWith(u8, result.text, REFUSED));
        try testing.expect(std.mem.find(u8, result.text, "pr.merge{...}") != null);
        try testing.expect(std.mem.find(u8, result.text, "issue.close{...}") != null);
    }

    // Shadowed locals skip forge prerun checks.
    {
        const source =
            \\local pr = { merge = function(t) return t end }
            \\local issue = { close = function(t) return t end }
            \\pr.merge{number=88}
            \\issue.close{number=42}
        ;
        try testing.expect(try parser.parse(source, .{}));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const calls = try literal_calls(arena.allocator(), &parser.ast);
        try testing.expectEqual(@as(usize, 0), calls.len);
    }
}
