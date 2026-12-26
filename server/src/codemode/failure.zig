//! The failure summary of a run that failed after calls ended: the call that failed and its
//! statement's line, the calls that ran, the statements with effects that did not run, and the
//! edits in place, so a retry does not redo them. Read-only calls and statements are counted,
//! not listed.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const model_text = @import("../harness/model_text.zig");
const ProtectedCall = @import("name_check.zig").ProtectedCall;
const catalog_module = @import("catalog.zig");
const Helper = @import("helpers.zig").Helper;
const trace_module = @import("trace.zig");
const hint_module = @import("hint.zig");
const git_ops = @import("../git/ops.zig");

/// The calls the summary lists before it counts the rest.
pub const CALLS_SHOWN: u32 = 16;
/// The statements not run the summary lists before it counts the rest.
pub const NOT_RUN_SHOWN: u32 = 8;
/// The edited files the summary names before it counts the rest.
pub const FILES_SHOWN: u32 = 4;
/// The bytes of a statement's first line the summary quotes.
pub const STMT_TEXT_MAX: u32 = 100;

/// The global helpers that only read: a statement with only these is counted, not listed.
const READS: std.EnumSet(Helper) = .initMany(
    &.{
        .lines,
        .wait_for,
        .procs,
        .disk,
        .stacks,
        .git,
        .search,
        .lessons,
        .files,
        .symbols,
        .me,
        .parent,
        .siblings,
        .subagent_list,
        .subagent_status,
        .db,
        .transcript,
    },
);

/// What the calls of a statement do. The order matters: a statement takes the largest.
pub const Effect = enum(u8) { none, read, write };

/// A top-level statement of the script.
pub const Stmt = struct {
    line: u32,
    /// Its first line, trimmed and cut to STMT_TEXT_MAX bytes.
    head: []const u8,
    effect: Effect,
    /// Its 1-based id (sK) in the report of a kept run; 0: not shown.
    id: u32 = 0,
    /// A table constructor in it holds always=true: it runs after an outcome stop too.
    always: bool = false,
    /// An if, while, repeat or return statement: a value it makes is read where it is made.
    condition: bool = false,
    /// The name its first value goes to (a local or a global, as `Binding`); none: 0.
    binds: u32 = 0,
    /// The names it reads, with the bodies of the script functions it calls.
    reads: []const u32 = &.{},
    /// Bindings read in the condition expression of an `if`/`while` statement (empty otherwise).
    cond_reads: []const u32 = &.{},
    /// Bindings the statement defines, assigns, or changes through an index.
    writes: []const u32 = &.{},
    bindings_complete: bool = true,
};

/// A name the analysis follows: a local's VarId, or a global's NameId with GLOBAL_BIT.
pub const GLOBAL_BIT: u32 = 1 << 31;

/// The most nodes the walk of one statement visits, with the bodies of the functions it calls;
/// past it the statement counts as one with effects.
pub const WALK_NODES_MAX: u32 = 1 << 16;
/// The most bindings of each kind a statement records. Past this limit, recovery stops.
pub const READS_MAX: u32 = 256;

/// Global functions of the base library and of the codemode globals that only compute.
const PURE_GLOBALS = std.StaticStringMap(void).initComptime(.{
    .{"ipairs"},   .{"pairs"},      .{"next"},      .{"select"},    .{"type"},        .{"tostring"},
    .{"tonumber"}, .{"error"},      .{"assert"},    .{"rawget"},    .{"rawequal"},    .{"rawlen"},
    .{"unpack"},   .{"text"},       .{"print"},     .{"filter"},    .{"map"},         .{"flat_map"},
    .{"each"},     .{"reduce"},     .{"take"},      .{"top"},       .{"slice"},       .{"contains"},
    .{"agg"},      .{"union"},      .{"concat"},    .{"count"},     .{"count_by"},    .{"group_by"},
    .{"index_by"}, .{"sort_by"},    .{"uniq"},      .{"sum"},       .{"stats"},       .{"first"},
    .{"join"},     .{"split"},      .{"pick"},      .{"entries"},   .{"partition"},   .{"or_else"},
    .{"keys"},     .{"values"},     .{"trim"},      .{"replace"},   .{"starts_with"}, .{"ends_with"},
    .{"reject"},   .{"drop"},       .{"last"},      .{"min_by"},    .{"max_by"},      .{"any"},
    .{"every"},    .{"none"},       .{"reverse"},   .{"compact"},   .{"chunk"},       .{"zip"},
    .{"pipe"},     .{"join_by"},    .{"left_join"}, .{"semi_join"}, .{"anti_join"},   .{"range"},
    .{"iterate"},  .{"take_while"}, .{"scan"},
});
/// Library tables whose functions only compute (table.insert and the like change a table the
/// script holds, not the world).
const PURE_LIBRARIES = std.StaticStringMap(void).initComptime(.{
    .{"string"}, .{"math"}, .{"utf8"}, .{"json"}, .{"re"}, .{"table"}, .{"console"},
});
/// The pure libraries whose functions change a table argument in place.
const ChangingLibrary = enum { table };
/// Pure string and data-helper methods (s:find(...), xs:filter(...)): they only compute
/// (any script callback argument is still walked for effects).
const PURE_METHODS = std.StaticStringMap(void).initComptime(.{
    .{"byte"},        .{"find"},       .{"format"},     .{"gmatch"},   .{"gsub"},     .{"len"},
    .{"lower"},       .{"match"},      .{"rep"},        .{"reverse"},  .{"sub"},      .{"upper"},
    .{"starts_with"}, .{"trim"},       .{"lines"},      .{"starts"},   .{"ends"},     .{"split"},
    .{"ends_with"},   .{"contains"},   .{"replace"},    .{"slice"},    .{"filter"},   .{"map"},
    .{"flat_map"},    .{"take"},       .{"top"},        .{"agg"},      .{"union"},    .{"concat"},
    .{"count"},       .{"count_by"},   .{"group_by"},   .{"index_by"}, .{"sort_by"},  .{"uniq"},
    .{"sum"},         .{"stats"},      .{"first"},      .{"join"},     .{"pick"},     .{"entries"},
    .{"partition"},   .{"or_else"},    .{"each"},       .{"reduce"},   .{"reject"},   .{"drop"},
    .{"last"},        .{"min_by"},     .{"max_by"},     .{"any"},      .{"every"},    .{"none"},
    .{"compact"},     .{"chunk"},      .{"zip"},        .{"pipe"},     .{"join_by"},  .{"left_join"},
    .{"semi_join"},   .{"anti_join"},  .{"where"},      .{"select"},   .{"extend"},   .{"pluck"},
    .{"having"},      .{"order_by"},   .{"offset"},     .{"limit"},    .{"distinct"}, .{"top_per"},
    .{"window"},      .{"inner_join"}, .{"union_all"},  .{"extract"},  .{"re_match"}, .{"re_find"},
    .{"re_find_all"}, .{"re_gsub"},    .{"take_while"}, .{"scan"},
});
/// Result pipe methods that only read (pagination and piped reads).
const READ_METHODS = std.StaticStringMap(void).initComptime(.{
    .{"next"}, .{"all"}, .{"read"},
});

/// A call that ended.
pub const Call = struct {
    name: []const u8,
    /// What it worked on: "path action step state".
    what: []const u8,
    failed: bool,
    /// A call without effects: counted, not listed.
    read: bool = false,
    outline_read: bool = false,
    /// The index of its top-level statement.
    stmt: u32 = 0,
    /// The run of its top-level statement, counted from 0 (a goto runs a statement again).
    run: u32 = 0,
    /// A streamed write whose successful result was not taken by the script.
    discarded_write: bool = false,
    /// Its `path` argument; "": none.
    path: []const u8 = "",
};

pub const Failure = struct {
    /// The index + 1 in `calls` of the call whose error ended the run; 0: the script's own error.
    failed: u32,
    calls: []const Call,
    /// The top-level statements with calls after the one the run stopped in.
    not_run: []const Stmt,
    /// The line of the statement the run stopped in.
    stopped: u32,
    /// The files that ok edits changed.
    edited: []const []const u8,
    /// The resume line of a kept run, with its example; "": the run is not kept.
    resume_text: []const u8 = "",
};

/// The top-level statements of `ast` with what they do when they run: the calls of the
/// statement, of the function expressions it does not bind to a name, and of the script
/// functions it calls or passes on. A catalog tool takes the tool's effect, a helper its kind,
/// a pure library function none, and a callee the script does not name (a parameter, a call's
/// value, an unknown global or method) counts as one with effects.
pub fn statements(
    arena: Allocator,
    ast: *const Ast,
    catalog: catalog_module.Catalog,
) Allocator.Error![]const Stmt {
    if (ast.body == 0) return &.{};
    return statements_of(arena, ast, ast.span_ids(ast.get(ast.body, .list)), catalog);
}

/// `statements` for the top-level statements `ids` of a parse that may not have ended yet.
pub fn statements_of(
    arena: Allocator,
    ast: *const Ast,
    ids: []const u32,
    catalog: catalog_module.Catalog,
) Allocator.Error![]const Stmt {
    const nodes = ast.nodes.slice();
    const lines = nodes.items(.line);
    const out = try arena.alloc(Stmt, ids.len);
    for (ids, out) |id, *st| st.* = .{
        .line = @intCast(@max(lines[id], 0)),
        .head = "",
        .effect = .none,
    };
    const spans = ast.top_spans.items;
    for (out, 0..) |*st, i| {
        // A statement's own bytes when the parse kept them; else its lines up to the next one.
        const kept = i < spans.len and spans[i].start < spans[i].end and
            spans[i].end <= ast.source.len;
        const next = if (i + 1 < out.len) out[i + 1].line else 0;
        const text = if (kept)
            try head(arena, ast.source[spans[i].start..spans[i].end], 1, 0)
        else
            try head(arena, ast.source, st.line, next);
        // A streamed source grows while the run goes on: the text is a copy.
        st.head = try arena.dupe(u8, text);
    }
    var walk: Walk = try .init(arena, ast, catalog);
    for (ids, out) |id, *st| try walk.statement(id, st);
    return out;
}

/// The effect walk of the statements of one parse.
const Walk = struct {
    arena: Allocator,
    ast: *const Ast,
    catalog: catalog_module.Catalog,
    /// The function each local is bound to (0: none), by VarId.
    local_fn: []u32,
    /// The function each global is bound to (0: none), by NameId.
    global_fn: []u32,
    /// The function expressions bound to a name: they run only where a call names them.
    bound: std.bit_set.Dynamic,
    stack: std.ArrayList(Item) = .empty,
    walked: std.ArrayList(u32) = .empty,
    reads: std.ArrayList(u32) = .empty,
    writes: std.ArrayList(u32) = .empty,
    bindings_complete: bool = true,
    visits: u32 = 0,
    effect: Effect = .none,

    const Item = struct { node: u32, proto: u32 };

    fn init(
        arena: Allocator,
        ast: *const Ast,
        catalog: catalog_module.Catalog,
    ) Allocator.Error!Walk {
        var walk: Walk = .{
            .arena = arena,
            .ast = ast,
            .catalog = catalog,
            .local_fn = try arena.alloc(u32, ast.vars.items.len),
            .global_fn = try arena.alloc(u32, ast.names.items.len),
            .bound = try .initEmpty(arena, ast.nodes.len),
        };
        @memset(walk.local_fn, 0);
        @memset(walk.global_fn, 0);
        const kinds = ast.nodes.items(.kind);
        for (kinds, 0..) |kind, id| switch (kind) {
            .local_function => {
                const node = ast.full(@intCast(id));
                const vars = ast.span_ids(node.vars);
                if (vars.len == 1 and vars[0] < walk.local_fn.len) {
                    walk.local_fn[vars[0]] = @intCast(node.v);
                }
            },
            .local_decl => {
                const node = ast.full(@intCast(id));
                const vars = ast.span_ids(node.vars);
                for (ast.span_ids(node.list), 0..) |value_id, i| {
                    if (i >= vars.len or kinds[value_id] != .function) continue;
                    walk.bound.set(value_id);
                    if (vars[i] < walk.local_fn.len) {
                        walk.local_fn[vars[i]] = @intCast(ast.full(value_id).v);
                    }
                }
            },
            .assign => {
                const node = ast.full(@intCast(id));
                const targets = ast.span_ids(node.list2);
                for (ast.span_ids(node.list), 0..) |value_id, i| {
                    if (i >= targets.len or kinds[value_id] != .function) continue;
                    const target = ast.full(targets[i]);
                    const proto: u32 = @intCast(ast.full(value_id).v);
                    switch (target.kind) {
                        .local => if (target.v < walk.local_fn.len) {
                            walk.bound.set(value_id);
                            walk.local_fn[@intCast(target.v)] = proto;
                        },
                        .global => if (target.a == 0 and target.name < walk.global_fn.len) {
                            walk.bound.set(value_id);
                            walk.global_fn[target.name] = proto;
                        },
                        else => {},
                    }
                }
            },
            else => {},
        };
        return walk;
    }

    /// The effect of the top-level statement `id`, its names read and its form.
    fn statement(walk: *Walk, id: u32, st: *Stmt) Allocator.Error!void {
        walk.stack.clearRetainingCapacity();
        walk.walked.clearRetainingCapacity();
        walk.reads.clearRetainingCapacity();
        walk.writes.clearRetainingCapacity();
        walk.bindings_complete = true;
        walk.visits = 0;
        walk.effect = .none;
        const ast = walk.ast;
        const node = ast.full(id);
        switch (node.kind) {
            .if_stmt, .while_stmt, .repeat_stmt, .return_stmt => st.condition = true,
            .local_decl => {
                const vars = ast.span_ids(node.vars);
                if (vars.len > 0) st.binds = vars[0];
            },
            .assign => {
                const targets = ast.span_ids(node.list2);
                if (targets.len > 0) st.binds = binding_of(ast, targets[0]);
            },
            else => {},
        }
        st.always = holds_always(ast, id);
        try walk.stack.append(walk.arena, .{ .node = id, .proto = ast.main });
        while (walk.stack.pop()) |item| {
            walk.visits += 1;
            if (walk.visits > WALK_NODES_MAX) {
                walk.effect = .write;
                break;
            }
            try walk.visit(item);
        }
        st.effect = walk.effect;
        st.reads = try walk.arena.dupe(u32, walk.reads.items);
        st.cond_reads = try walk.condition_reads(id);
        st.writes = try walk.arena.dupe(u32, walk.writes.items);
        st.bindings_complete = walk.bindings_complete;
    }
    /// Collects bindings read directly inside the condition expression(s) of `if`/`while`.
    fn condition_reads(walk: *Walk, id: u32) Allocator.Error![]const u32 {
        const ast = walk.ast;
        const node = ast.full(id);
        walk.stack.clearRetainingCapacity();
        walk.walked.clearRetainingCapacity();
        walk.reads.clearRetainingCapacity();
        walk.visits = 0;
        switch (node.kind) {
            .if_stmt => try walk.push_list(node.list, ast.main),
            .while_stmt => try walk.push(node.a, ast.main),
            else => return &.{},
        }
        while (walk.stack.pop()) |item| {
            walk.visits += 1;
            if (walk.visits > WALK_NODES_MAX) break;
            const n = ast.full(item.node);
            switch (n.kind) {
                .local, .upvalue, .global => {
                    const name = walk.name_of(n, item.proto);
                    try walk.binding(&walk.reads, name);
                    if (n.kind == .global and n.a != 0) try walk.push(n.a, item.proto);
                },
                else => {
                    for ([_]u32{ n.a, n.b, n.c, n.d }) |child| try walk.push(child, item.proto);
                    try walk.push_list(n.list, item.proto);
                    try walk.push_list(n.list2, item.proto);
                },
            }
        }
        return try walk.arena.dupe(u32, walk.reads.items);
    }

    fn visit(walk: *Walk, item: Item) Allocator.Error!void {
        const ast = walk.ast;
        const node = ast.full(item.node);
        switch (node.kind) {
            .function => if (!walk.bound.isSet(item.node)) try walk.body(@intCast(node.v)),
            .local_decl, .local_function => {
                for (ast.span_ids(node.vars)) |name| try walk.binding(&walk.writes, name);
                try walk.push_list(node.list, item.proto);
            },
            .local, .upvalue, .global => {
                const name = walk.name_of(node, item.proto);
                try walk.binding(&walk.reads, name);
                if (node.kind == .global and node.a != 0) try walk.push(node.a, item.proto);
            },
            .call => {
                try walk.call(node, item.proto);
                try walk.push(node.a, item.proto);
                try walk.push_list(node.list, item.proto);
            },
            .method_call => {
                const args = ast.span_ids(node.list);
                for (args) |arg| {
                    const passed = walk.proto_of(ast.full(arg), item.proto);
                    if (passed != 0) try walk.body(passed);
                }
                const method = if (node.name != 0) ast.name_text(node.name) else "";
                if (PURE_METHODS.has(method)) {
                    // Pure helper/string method: effects come only from walked args/callbacks.
                } else if (READ_METHODS.has(method)) {
                    walk.note(.read);
                } else {
                    walk.note(.write);
                }
                try walk.push(node.a, item.proto);
                try walk.push_list(node.list, item.proto);
            },
            .assign => {
                // A plain name it assigns is written, not read.
                for (ast.span_ids(node.list2)) |target| {
                    const name = walk.name_of(ast.full(target), item.proto);
                    if (name != 0) {
                        try walk.binding(&walk.writes, name);
                    } else {
                        try walk.mutation(target, item.proto);
                        try walk.push(target, item.proto);
                    }
                }
                try walk.push_list(node.list, item.proto);
            },
            else => {
                for ([_]u32{ node.a, node.b, node.c, node.d }) |child| {
                    try walk.push(child, item.proto);
                }
                try walk.push_list(node.list, item.proto);
                try walk.push_list(node.list2, item.proto);
            },
        }
    }

    /// The effect of one call: a script function's body is walked; else its callee's class.
    fn call(walk: *Walk, node: ast_module.Full, proto: u32) Allocator.Error!void {
        const ast = walk.ast;
        const args = ast.span_ids(node.list);
        // A script function passed as a value may run in the call (table.sort(t, f), pcall(f)).
        for (args) |arg| {
            const passed = walk.proto_of(ast.full(arg), proto);
            if (passed != 0) try walk.body(passed);
        }
        const callee = ast.full(node.a);
        const target = walk.proto_of(callee, proto);
        // A script function changes a table through its parameter, a table function through
        // its argument: the name at the base of each argument is written, as an indexed
        // assignment writes it.
        if (target != 0 or passes_function(walk, args, proto) or walk.changes_arguments(callee)) {
            for (args) |arg| try walk.mutation(arg, proto);
        }
        if (target != 0) return walk.body(target);
        if (callee.kind == .global and callee.a == 0) {
            const name = ast.name_text(callee.name);
            if (std.meta.stringToEnum(ProtectedCall, name)) |protected| {
                // try(expr) runs nothing of its own: the calls of expr are walked as they are.
                if (protected == .@"try") return;
                // pcall(f, ...) runs f: f's class is the call's.
                if (args.len == 0) return;
                const first = ast.full(args[0]);
                if (first.kind == .function or walk.proto_of(first, proto) != 0) return;
                return walk.note(walk.class_of(first));
            }
        }
        if (callee.kind == .global and callee.a == 0 and
            std.meta.stringToEnum(Helper, ast.name_text(callee.name)) == .git)
        {
            if (try walk.git_class(args)) |class| return walk.note(class);
        }
        walk.note(walk.class_of(callee));
    }

    /// The effect of `git{"commit", ...}` or `git{args={...}}`: the class of its literal argv,
    /// a write when an item is no literal string. null: the report form (`git{staged=true}`).
    fn git_class(walk: *Walk, args: []const u32) Allocator.Error!?Effect {
        const ast = walk.ast;
        if (args.len == 0) return null;
        const table = ast.full(args[0]);
        if (table.kind != .table) return null;
        const keys = ast.span_ids(table.list2);
        var items: std.ArrayList(u32) = .empty;
        var named: ?u32 = null;
        for (ast.span_ids(table.list), 0..) |item, index| {
            const key = if (index < keys.len) keys[index] else 0;
            if (key == 0) {
                try items.append(walk.arena, item);
                continue;
            }
            const key_node = ast.full(key);
            if (key_node.kind != .string) continue;
            const GitField = enum { args };
            if (std.meta.stringToEnum(GitField, ast.str_text(@intCast(key_node.v))) == .args) {
                named = item;
            }
        }
        if (items.items.len == 0) {
            const list = ast.full(named orelse return null);
            if (list.kind != .table) return .write;
            try items.appendSlice(walk.arena, ast.span_ids(list.list));
        }
        if (items.items.len > git_ops.ARGS_MAX) return .read;
        const argv = try walk.arena.alloc([]const u8, items.items.len);
        for (argv, items.items) |*slot, item| {
            const node = ast.full(item);
            if (node.kind != .string) return .write;
            slot.* = ast.str_text(@intCast(node.v));
        }
        return switch (try git_ops.classify_args(walk.arena, argv)) {
            .ok => |class| if (class.might_mutate() or class.is_network()) .write else .read,
            // The call raises this text and runs no git.
            .err => .read,
        };
    }

    /// A script function among the arguments runs in the call, with the other arguments.
    fn passes_function(walk: *const Walk, args: []const u32, proto: u32) bool {
        for (args) |arg| {
            if (walk.proto_of(walk.ast.full(arg), proto) != 0) return true;
        }
        return false;
    }

    /// A library function that changes a table it gets (table.insert, table.sort).
    fn changes_arguments(walk: *const Walk, callee: ast_module.Full) bool {
        const ast = walk.ast;
        if (callee.kind != .index) return false;
        const table = ast.full(callee.a);
        if (table.kind != .global or table.a != 0) return false;
        return std.meta.stringToEnum(ChangingLibrary, ast.name_text(table.name)) != null;
    }

    /// The effect of calling `callee`, a node that is no script function.
    fn class_of(walk: *const Walk, callee: ast_module.Full) Effect {
        const ast = walk.ast;
        switch (callee.kind) {
            .index => {
                if (callee.v == 0) return .write;
                const table = ast.full(callee.a);
                if (table.kind != .global or table.a != 0) return .write;
                const library = ast.name_text(table.name);
                if (walk.global_fn[table.name] != 0) return .write;
                return if (PURE_LIBRARIES.has(library)) .none else .write;
            },
            .global => {
                if (callee.a != 0) return .write;
                const name = ast.name_text(callee.name);
                if (PURE_GLOBALS.has(name)) return .none;
                const Builtin = enum { read, grep, load, help, write, edit, run };
                if (std.meta.stringToEnum(Builtin, name)) |builtin| return switch (builtin) {
                    .read, .grep, .load, .help => .read,
                    .write, .edit, .run => .write,
                };
                if (std.meta.stringToEnum(Helper, name)) |helper| {
                    if (trace_module.ENTRIES.contains(helper)) return .write;
                    if (READS.contains(helper)) return .read;
                    return .none;
                }
                const tool = walk.catalog.find(name) orelse return .write;
                return if (tool.effect == .read) .read else .write;
            },
            else => return .write,
        }
    }

    /// The script function a name is bound to (0: none).
    fn proto_of(walk: *const Walk, node: ast_module.Full, proto: u32) u32 {
        switch (node.kind) {
            .local => return if (node.v < walk.local_fn.len) walk.local_fn[@intCast(node.v)] else 0,
            .upvalue => {
                const variable = walk.upvalue_var(node, proto);
                if (variable == 0 or variable >= walk.local_fn.len) return 0;
                return walk.local_fn[variable];
            },
            .global => {
                if (node.a != 0 or node.name >= walk.global_fn.len) return 0;
                return walk.global_fn[node.name];
            },
            else => return 0,
        }
    }

    /// The name a read of `node` reads, as a binding (0: none).
    fn name_of(walk: *const Walk, node: ast_module.Full, proto: u32) u32 {
        return switch (node.kind) {
            .local => @intCast(node.v),
            .upvalue => walk.upvalue_var(node, proto),
            .global => if (node.a == 0) GLOBAL_BIT | node.name else 0,
            else => 0,
        };
    }

    fn upvalue_var(walk: *const Walk, node: ast_module.Full, proto: u32) u32 {
        const ast = walk.ast;
        if (proto >= ast.protos.items.len) return 0;
        const upvals = ast.protos.items[proto].upvals;
        if (node.v >= upvals.len) return 0;
        return ast.upvals.items[upvals.start + @as(u32, @intCast(node.v))].variable;
    }

    /// Walks the body of the script function `proto` once per statement.
    fn body(walk: *Walk, proto: u32) Allocator.Error!void {
        if (proto == 0 or proto == walk.ast.main or proto >= walk.ast.protos.items.len) return;
        for (walk.walked.items) |seen| {
            if (seen == proto) return;
        }
        try walk.walked.append(walk.arena, proto);
        try walk.push(walk.ast.protos.items[proto].body, proto);
    }

    fn push(walk: *Walk, node: u32, proto: u32) Allocator.Error!void {
        if (node == 0) return;
        try walk.stack.append(walk.arena, .{ .node = node, .proto = proto });
    }

    fn push_list(walk: *Walk, span: ast_module.Span, proto: u32) Allocator.Error!void {
        for (walk.ast.span_ids(span)) |child| try walk.push(child, proto);
    }

    fn binding(walk: *Walk, names: *std.ArrayList(u32), name: u32) Allocator.Error!void {
        if (name == 0) return;
        for (names.items) |seen| {
            if (seen == name) return;
        }
        if (names.items.len >= READS_MAX) {
            walk.bindings_complete = false;
            return;
        }
        try names.append(walk.arena, name);
    }

    /// An indexed assignment changes the binding at the base of the index chain.
    fn mutation(walk: *Walk, target: u32, proto: u32) Allocator.Error!void {
        var base = target;
        for (0..WALK_NODES_MAX) |_| {
            const node = walk.ast.full(base);
            if (node.kind != .index) return walk.binding(&walk.writes, walk.name_of(node, proto));
            base = node.a;
        }
        walk.bindings_complete = false;
    }

    fn note(walk: *Walk, effect: Effect) void {
        if (@backingInt(effect) > @backingInt(walk.effect)) walk.effect = effect;
    }
};

/// The binding an assignment target names (0: not a plain name).
fn binding_of(ast: *const Ast, id: u32) u32 {
    const node = ast.full(id);
    return switch (node.kind) {
        .local => @intCast(node.v),
        .global => if (node.a == 0) GLOBAL_BIT | node.name else 0,
        else => 0,
    };
}

/// A table constructor in the statement holds `always=true` (not inside a function expression).
fn holds_always(ast: *const Ast, id: u32) bool {
    var stack: [256]u32 = undefined;
    var count: usize = 1;
    stack[0] = id;
    var visits: u32 = 0;
    while (count > 0 and visits < WALK_NODES_MAX) : (visits += 1) {
        count -= 1;
        const node = ast.full(stack[count]);
        if (node.kind == .function or node.kind == .local_function) continue;
        if (node.kind == .table) {
            const keys = ast.span_ids(node.list2);
            const values = ast.span_ids(node.list);
            for (keys, 0..) |key, i| {
                if (key == 0 or i >= values.len) continue;
                const k = ast.full(key);
                if (k.kind != .string) continue;
                if (!std.mem.eql(u8, ast.str_text(@intCast(k.v)), "always")) continue;
                if (ast.nodes.items(.kind)[values[i]] == .true) return true;
            }
        }
        const singles = [_]u32{ node.a, node.b, node.c, node.d };
        const lists = [_][]const u32{ ast.span_ids(node.list), ast.span_ids(node.list2) };
        for (singles) |child| {
            if (child != 0 and count < stack.len) {
                stack[count] = child;
                count += 1;
            }
        }
        for (lists) |list| for (list) |child| {
            if (child != 0 and count < stack.len) {
                stack[count] = child;
                count += 1;
            }
        };
    }
    return false;
}

/// The index of the last statement that starts at or before `line`.
pub fn stmt_at(stmts: []const Stmt, line: u32) ?usize {
    var low: usize = 0;
    var high: usize = stmts.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (stmts[mid].line <= line) low = mid + 1 else high = mid;
    }
    return if (low == 0) null else low - 1;
}

/// The bytes of a list expression that `loop_note` repeats; a longer one is named `xs`.
const LOOP_LIST_MAX = 60;

/// The rewrite of the first Lua loop (`for`/`while`/`repeat`) of a script, with the names
/// of that loop, or "" when the script has none. A model copies the form that it sees last, so
/// the note shows its own loop as a functional pipeline and does not only name the rule.
pub fn loop_note(arena: Allocator, ast: *const Ast) Allocator.Error![]const u8 {
    const Iterator = enum { ipairs, pairs };
    const LoopKind = enum { ipairs, pairs, gen_other, num_for, while_loop, repeat_loop };
    var first: ?struct { line: u32, kind: LoopKind } = null;
    var count: u32 = 0;
    for (ast.nodes.items(.kind), 0..) |kind, id| {
        const loop_kind: LoopKind = switch (kind) {
            .gen_for => blk: {
                const loop = ast.full(@intCast(id));
                const sources = ast.span_ids(loop.list);
                if (sources.len == 1) {
                    const call = ast.full(sources[0]);
                    if (call.kind == .call) {
                        const callee = ast.full(call.a);
                        if (callee.kind == .global and callee.a == 0) {
                            if (std.meta.stringToEnum(Iterator, ast.name_text(callee.name))) |over| {
                                break :blk switch (over) {
                                    .ipairs => .ipairs,
                                    .pairs => .pairs,
                                };
                            }
                        }
                    }
                }
                break :blk .gen_other;
            },
            .num_for => .num_for,
            .while_stmt => .while_loop,
            .repeat_stmt => .repeat_loop,
            else => continue,
        };
        count += 1;
        const line: u32 = @intCast(@max(ast.nodes.items(.line)[id], 1));
        if (first == null or line < first.?.line) first = .{ .line = line, .kind = loop_kind };
    }
    const loop = first orelse return "";
    const more = if (count > 1) try arena.print(" ({d} loops in this script)", .{count}) else "";
    const text = source_line(ast.source, loop.line);
    return switch (loop.kind) {
        .ipairs => blk: {
            const names = between(text, "for ", " in ") orelse "_, x";
            const item = std.mem.trim(u8, names[if (std.mem.findScalarLast(u8, names, ',')) |comma|
                comma + 1
            else
                0..], " \t");
            const list = loop_list(text, "ipairs");
            break :blk arena.print(
                "loop: line {d} is a for/ipairs loop{s}. Write it {s}:map(function({s}) ... return " ++
                    "value end). run{{}}, edit{{}} and other effects work in the callback; " ++
                    ":flat_map nests, :where(p) filters, :each(fn) stops on return false, :first(p) stops early.",
                .{ loop.line, more, list, item },
            );
        },
        .pairs => blk: {
            const list = loop_list(text, "pairs");
            break :blk arena.print(
                "loop: line {d} is a for/pairs loop{s}. Write it {s}:entries():map(function(e) ... " ++
                    "return value end) with e.key and e.value.",
                .{ loop.line, more, list },
            );
        },
        .gen_other => arena.print(
            "loop: line {d} is a for-in loop{s}. Rewrite as xs:map/:each/:reduce/:flat_map or " ++
                "re.find_all(s, pat):map(fn) (never recursion as a loop substitute).",
            .{ loop.line, more },
        ),
        .num_for => blk: {
            const var_name = std.mem.trim(u8, between(text, "for ", "=") orelse "i", " \t");
            const bounds_raw = between(text, "=", " do") orelse "1, n";
            const bounds = std.mem.trim(u8, bounds_raw, " \t");
            const shown_bounds = if (bounds.len > 0 and bounds.len <= LOOP_LIST_MAX) bounds else "1, n";
            break :blk arena.print(
                "loop: line {d} is a numeric for loop{s}. Write it range({s}):map(function({s}) ... " ++
                    "return value end) (or :each/:reduce/:scan; never recursion as a loop substitute).",
                .{ loop.line, more, shown_bounds, if (var_name.len > 0) var_name else "i" },
            );
        },
        .while_loop, .repeat_loop => arena.print(
            "loop: line {d} is a {s} loop{s}. Use iterate(init, fn, max), xs:take_while(fn), " ++
                "xs:scan(init, fn), or xs:each(fn) (return false to stop; never recursion as a loop substitute).",
            .{ loop.line, if (loop.kind == .while_loop) "while" else "repeat", more },
        ),
    };
}

/// The text of line `number` (from 1) of `source`.
fn source_line(source: []const u8, number: u32) []const u8 {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var at: u32 = 1;
    while (lines.next()) |text| : (at += 1) {
        if (at == number) return text;
    }
    return "";
}

fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, text, open) orelse return null) + open.len;
    const end = std.mem.findPos(u8, text, start, close) orelse return null;
    return text[start..end];
}

/// The list that `iterator` walks in the loop line as a method receiver: `xs`, `({3, 4})`.
fn loop_list(text: []const u8, iterator: []const u8) []const u8 {
    const start = (std.mem.find(u8, text, iterator) orelse return "xs") + iterator.len;
    const end = std.mem.findLast(u8, text, " do") orelse text.len;
    if (end <= start) return "xs";
    const list = std.mem.trim(u8, text[start..end], " \t");
    if (list.len < 3 or list.len > LOOP_LIST_MAX) return "xs";
    if (list[0] != '(' or list[list.len - 1] != ')') return "xs";
    // The parentheses of the call are also those that a table literal needs before `:`.
    if (list[1] == '{') return list;
    const name = list[1 .. list.len - 1];
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.') return list;
    }
    return name;
}
/// The first line of the statement at `line`, up to the next statement's line (0: the end):
/// trimmed, cut at STMT_TEXT_MAX bytes on a character start; "…" marks a cut.
fn head(arena: Allocator, source: []const u8, line: u32, next: u32) Allocator.Error![]const u8 {
    var start: usize = 0;
    var number: u32 = 1;
    while (number < line) : (number += 1) {
        const nl = std.mem.findScalarPos(u8, source, start, '\n') orelse return "";
        start = nl + 1;
    }
    var end = source.len;
    if (next > line) {
        var at = start;
        var n = line;
        while (n < next) : (n += 1) {
            const nl = std.mem.findScalarPos(u8, source, at, '\n') orelse break;
            at = nl + 1;
        }
        end = @max(at, start);
    }
    var text = std.mem.trim(u8, source[start..end], " \t\r\n");
    var cut = false;
    if (std.mem.findScalar(u8, text, '\n')) |nl| {
        text = std.mem.trimEnd(u8, text[0..nl], " \t\r");
        cut = true;
    }
    if (text.len > STMT_TEXT_MAX) {
        var n: usize = STMT_TEXT_MAX;
        while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
        text = text[0..n];
        cut = true;
    }
    if (cut) return arena.print("{s}…", .{text});
    return text;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// A call the `calls` rows list: one with effects, or a failed read, other than the failed one.
fn listed(f: Failure, i: usize) bool {
    const c = f.calls[i];
    return (!c.read or c.failed) and i + 1 != f.failed;
}

/// The summary line, the calls with effects, the statements with effects not run and the
/// edits in place.
pub fn render(w: *Writer, f: Failure) Writer.Error!void {
    assert(f.failed <= f.calls.len);
    var ok: usize = 0;
    var ok_reads: usize = 0;
    var outlines: usize = 0;
    var outlines_before_failure: usize = 0;
    for (f.calls, 1..) |c, number| {
        if (c.failed) continue;
        ok += 1;
        if (c.read) ok_reads += 1;
        if (c.outline_read) {
            outlines += 1;
            if (number < f.failed) outlines_before_failure += 1;
        }
    }
    ok += outlines;
    ok_reads += outlines;
    var not_run_reads: usize = 0;
    for (f.not_run) |st| {
        if (st.effect != .write) not_run_reads += 1;
    }
    try w.writeAll("summary: ");
    if (f.failed > 0) {
        const c = f.calls[f.failed - 1];
        const number = f.failed + outlines_before_failure;
        try w.print(
            "call {d} failed (line {d}): {s}",
            .{ number, f.stopped, catalog_module.shown_name(c.name) },
        );
        if (c.what.len > 0) {
            try w.writeByte(' ');
            try model_text.raw(w, c.what);
        }
    } else {
        const calls = f.calls.len + outlines;
        try w.print(
            "the script failed at line {d} after {d} {s}",
            .{ f.stopped, calls, plural(calls, "call", "calls") },
        );
    }
    try w.print("; {d} ok", .{ok});
    if (ok_reads > 0) try w.print(" ({d} read-only)", .{ok_reads});
    try w.print("; {d} not run", .{f.not_run.len});
    if (not_run_reads > 0) try w.print(" ({d} read-only)", .{not_run_reads});
    var rows: usize = 0;
    for (0..f.calls.len) |i| {
        if (listed(f, i)) rows += 1;
    }
    if (rows > 0) {
        const k = @min(rows, CALLS_SHOWN);
        try w.print("\ncalls[{d}]{{n,status,tool,arg:raw}}:", .{k});
        var n: usize = 0;
        var number: usize = 0;
        for (f.calls, 0..) |c, i| {
            number += 1;
            defer number += @intFromBool(c.outline_read and !c.failed);
            if (!listed(f, i) or n == k) continue;
            n += 1;
            try w.print("\n  {d},", .{number});
            try model_text.cell(w, if (c.failed) "failed" else "ok");
            try w.writeByte(',');
            try model_text.cell(w, catalog_module.shown_name(c.name));
            try w.writeByte(',');
            try model_text.raw(w, c.what);
        }
        if (k < rows) try w.print("\nshown: {d} of {d} calls with effects", .{ k, rows });
    }
    const effects = f.not_run.len - not_run_reads;
    if (effects > 0) {
        const k = @min(effects, NOT_RUN_SHOWN);
        const ids = f.resume_text.len > 0;
        try w.print("\nnot_run[{d}]{{{s}line,code:raw}}:", .{ k, if (ids) "id," else "" });
        var n: usize = 0;
        for (f.not_run) |st| {
            if (st.effect != .write or n == k) continue;
            n += 1;
            if (ids) {
                try w.print("\n  s{d},{d},", .{ st.id, st.line });
            } else {
                try w.print("\n  {d},", .{st.line});
            }
            try model_text.raw(w, st.head);
        }
        if (k < effects) try w.print(
            "\nshown: {d} of {d} statements with effects",
            .{ k, effects },
        );
    }
    if (f.edited.len > 0) {
        try w.writeAll("\nedits in place: ");
        for (f.edited[0..@min(f.edited.len, FILES_SHOWN)], 0..) |path, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(path);
        }
        if (f.edited.len > FILES_SHOWN) try w.print(
            " and {d} more files",
            .{f.edited.len - FILES_SHOWN},
        );
        try w.writeAll(" (applied: a retry must not redo them)");
    }
    if (f.resume_text.len > 0) {
        try w.writeByte('\n');
        try w.writeAll(f.resume_text);
    }
}

/// Actionable `Next step:` guidance for a partial script failure: tells the caller not to redo
/// applied edits and points to the failed tool or first remaining write statement.
pub fn next_step(arena: Allocator, f: Failure) Allocator.Error![]const u8 {
    assert(f.failed <= f.calls.len);
    var first_write: ?Stmt = null;
    for (f.not_run) |st| {
        if (st.effect == .write) {
            first_write = st;
            break;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "Next step: ");
    if (f.edited.len > 0) {
        try out.print(
            arena,
            "keep the {d} applied {s} (do not replay them); ",
            .{ f.edited.len, plural(f.edited.len, "edit", "edits") },
        );
    }
    if (f.failed > 0) {
        const shown = catalog_module.shown_name(f.calls[f.failed - 1].name);
        try out.print(
            arena,
            "fix the failed {s} call (signature({f}) shows its fields)",
            .{ shown, std.json.fmt(shown, .{}) },
        );
    } else {
        try out.print(arena, "fix the Lua error at line {d}", .{f.stopped});
    }
    if (first_write) |st| {
        try out.print(arena, " and resume from line {d} ({s}).", .{ st.line, st.head });
    } else {
        try out.append(arena, '.');
    }
    return out.items;
}

/// A tool call as the script wrote it: its tool name and its source text.
pub const Site = struct {
    name: []const u8,
    text: []const u8,
};

/// The longest source text of a site; a longer one keeps its first SITE_TEXT_KEPT bytes and "…".
const SITE_TEXT_MAX: usize = 100;
const SITE_TEXT_KEPT: usize = 97;

/// Bare globals and helpers that make one call each: a site of their own name.
const ONE_CALL = std.StaticStringMap(void).initComptime(.{
    .{"read"},  .{"write"},   .{"edit"},     .{"grep"}, .{"run"},
    .{"files"}, .{"symbols"}, .{"db"},       .{"git"},  .{"skill"},
    .{"http"},  .{"img"},     .{"ask_user"},
});
/// The words after which the order of the calls cannot be told from the source: a branch, a
/// loop, a function, or a helper that makes many calls.
const MANY = std.StaticStringMap(void).initComptime(.{
    .{"for"},   .{"while"}, .{"repeat"}, .{"function"}, .{"goto"},  .{"if"},
    .{"and"},   .{"or"},    .{"pcall"},  .{"xpcall"},   .{"tests"}, .{"headless"},
    .{"steps"}, .{"gate"},

    .{
        "claim",
    },
    .{"check"},
});

fn is_word(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

/// The index after the `{...}` or `(...)` at `i` (spaces first); null when none starts there
/// or it does not close.
fn args_end(code: []const u8, i: usize) ?usize {
    var j = i;
    while (j < code.len and (code[j] == ' ' or code[j] == '\t')) j += 1;
    if (j >= code.len or (code[j] != '{' and code[j] != '(')) return null;
    var depth: usize = 0;
    // Each pass moves `j` forward by at least one byte.
    while (j < code.len) {
        const skipped = hint_module.lua_skip(code, j);
        if (skipped != j) {
            j = skipped;
            continue;
        }
        switch (code[j]) {
            '{', '(', '[' => depth += 1,
            '}', ')', ']' => depth -|= 1,
            else => {},
        }
        j += 1;
        if (depth == 0) return j;
    }
    return null;
}

/// The tool calls of a straight-line script in source order, in `arena`. Null when the order of
/// the calls cannot be told from the source: a loop, a function or a helper that makes many calls.
pub fn call_sites(arena: Allocator, code: []const u8) Allocator.Error!?[]const Site {
    var sites: std.ArrayList(Site) = .empty;
    var i: usize = 0;
    // Each pass moves `i` forward by at least one byte.
    while (i < code.len) {
        const skipped = hint_module.lua_skip(code, i);
        if (skipped != i) {
            i = skipped;
            continue;
        }
        if (!is_word(code[i]) or (i > 0 and is_word(code[i - 1]))) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < code.len and is_word(code[i])) i += 1;
        const word = code[start..i];
        const after_dot = start > 0 and (code[start - 1] == '.' or code[start - 1] == ':');
        if (after_dot) continue;
        if (MANY.has(word)) return null;
        var name: []const u8 = "";
        if (ONE_CALL.has(word)) {
            name = word;
        }
        if (name.len == 0) continue;
        const end = args_end(code, i) orelse continue;
        const whole = code[start..end];
        var text = whole;
        if (whole.len > SITE_TEXT_MAX) {
            var kept: usize = SITE_TEXT_KEPT;
            while (kept > 0 and (whole[kept] & 0xC0) == 0x80) kept -= 1;
            text = try arena.print("{s}…", .{whole[0..kept]});
        }
        try sites.append(arena, .{ .name = name, .text = text });
        i = end;
    }
    return sites.items;
}

/// The error is the argument error of the call `name`, raised before the call was made: after
/// its `[string "codemode"]:N: ` place, it starts with "NAME:".
fn names_call(err: []const u8, name: []const u8) bool {
    var rest = err;
    if (std.mem.startsWith(u8, rest, "[string ")) {
        const place_end = std.mem.find(u8, rest, ": ") orelse return false;
        rest = rest[place_end + 2 ..];
    }
    return std.mem.startsWith(u8, rest, name) and rest.len > name.len and rest[name.len] == ':';
}

/// "did not run: edit{...}; git{}": the calls a straight-line script wrote after the one that
/// failed, so a retry sends only them; "" when that is not known. `started`: the calls the
/// script made; `tool_failed`: the last of them raised the error, else `err` may be one call's
/// argument error raised before it was made. At most `shown` calls, then "; N more".
pub fn not_run_line(
    arena: Allocator,
    code: []const u8,
    err: []const u8,
    started: usize,
    tool_failed: bool,
    shown: usize,
) Allocator.Error![]const u8 {
    assert(shown > 0);
    const sites = (try call_sites(arena, code)) orelse return "";
    if (started > sites.len) return "";
    var from: usize = 0;
    if (tool_failed and started > 0) {
        from = started;
    } else if (started < sites.len and names_call(err, sites[started].name)) {
        from = started + 1;
    } else return "";
    if (from >= sites.len) return "";
    var w: std.ArrayList(u8) = .empty;
    for (sites[from..], 0..) |site, k| {
        if (k == shown) {
            try w.print(arena, "; {d} more", .{sites.len - from - shown});
            break;
        }
        try w.appendSlice(arena, if (k == 0) "did not run: " else "; ");
        try w.appendSlice(arena, site.text);
    }
    return w.items;
}

const testing = std.testing;

fn rendered(f: Failure) ![]const u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try render(&out.writer, f);
    return out.toOwnedSlice();
}

test "codemode failure: a failed call names its line; ok edits are listed and in place; reads are counted" {
    const calls = [_]Call{
        .{ .name = "read", .what = "a.txt", .failed = false, .read = true },
        .{ .name = "edit", .what = "b.txt", .failed = false, .stmt = 1, .path = "b.txt" },
        .{ .name = "read", .what = "none.txt", .failed = true, .read = true, .stmt = 2 },
    };
    const not_run = [_]Stmt{
        .{ .line = 4, .head = "write{path=\"c.txt\"}", .effect = .write },
        .{ .line = 5, .head = "text(read{path=\"d\"})", .effect = .read },
    };
    const text = try rendered(
        .{ .failed = 3, .calls = &calls, .not_run = &not_run, .stopped = 3, .edited = &.{"b.txt"} },
    );
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\summary: call 3 failed (line 3): read none.txt; 2 ok (1 read-only); 2 not run (1 read-only)
        \\calls[1]{n,status,tool,arg:raw}:
        \\  2,ok,edit,b.txt
        \\not_run[1]{line,code:raw}:
        \\  4,write{path="c.txt"}
        \\edits in place: b.txt (applied: a retry must not redo them)
    , text);
}

test "codemode failure: the script's own error names the line and the count of calls" {
    const calls = [_]Call{.{ .name = "bash", .what = "", .failed = false }};
    const text = try rendered(
        .{ .failed = 0, .calls = &calls, .not_run = &.{}, .stopped = 2, .edited = &.{} },
    );
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\summary: the script failed at line 2 after 1 call; 1 ok; 0 not run
        \\calls[1]{n,status,tool,arg:raw}:
        \\  1,ok,run,
    , text);
}

test "codemode failure: past the limits the rows and the files end with a count" {
    var calls: [CALLS_SHOWN + 2]Call = undefined;
    for (&calls) |*c| c.* = .{ .name = "edit", .what = "x", .failed = false };
    calls[calls.len - 1].failed = true;
    var not_run: [NOT_RUN_SHOWN + 1]Stmt = undefined;
    for (&not_run, 0..) |*st, i| st.* = .{
        .line = @intCast(10 + i),
        .head = "w()",
        .effect = .write,
    };
    const text = try rendered(
        .{
            .failed = calls.len,
            .calls = &calls,
            .not_run = &not_run,
            .stopped = 9,
            .edited = &.{ "a", "b", "c", "d", "e" },
        },
    );
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\nshown: 16 of 17 calls with effects\n") != null);
    try testing.expect(std.mem.find(u8, text, "\nshown: 8 of 9 statements with effects\n") != null);
    try testing.expect(
        std.mem.endsWith(
            u8,
            text,
            "edits in place: a, b, c, d and 1 more files (applied: a retry must not redo them)",
        ),
    );
}

test "codemode failure: a statement's head is its first line, cut with a mark" {
    const source = "  x = 1  \ny = f(\n  2)\n\nz = 3";
    try testing.expectEqualStrings("x = 1", try head(testing.allocator, source, 1, 2));
    const two = try head(testing.allocator, source, 2, 5);
    defer testing.allocator.free(two);
    try testing.expectEqualStrings("y = f(…", two);
    try testing.expectEqualStrings("z = 3", try head(testing.allocator, source, 5, 0));
    const long: [STMT_TEXT_MAX + 5]u8 = @splat('a');
    const cut = try head(testing.allocator, &long, 1, 0);
    defer testing.allocator.free(cut);
    try testing.expectEqual(STMT_TEXT_MAX + "…".len, cut.len);
}

test "codemode failure: call sites of a straight-line script; a loop or a helper of many calls gives none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sites = (try call_sites(
        a,
        "local r = read{path='a(b'}\ntext(r)\nedit {path='x'} " ++
            "git{}\nx.git(1)",
    )).?;
    try testing.expectEqual(3, sites.len);
    try testing.expectEqualStrings("read", sites[0].name);
    try testing.expectEqualStrings("read{path='a(b'}", sites[0].text);
    try testing.expectEqualStrings("edit", sites[1].name);
    try testing.expectEqualStrings("edit {path='x'}", sites[1].text);
    try testing.expectEqualStrings("git{}", sites[2].text);
    try testing.expectEqual(null, try call_sites(a, "for i = 1, 2 do read{path=i} end"));
    try testing.expectEqual(null, try call_sites(a, "read{path='a'} check{}"));
    // A comment or a string that names a call is no site.
    try testing.expectEqual(
        0,
        (try call_sites(a, "-- read{path='a'}\nlocal s = 'read{}'")).?.len,
    );
    const xs: [100]u8 = @splat('x');
    const long = (try call_sites(a, "write{content='" ++ xs ++ "'}")).?;
    try testing.expectEqualStrings("write{content='" ++ xs[0..82] ++ "…", long[0].text);
}

test "codemode failure: the did-not-run line after a tool error, after an argument error, and past its limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const code = "read{path='a'}\nwrite{path='b'}\ngit{}";
    try testing.expectEqualStrings(
        "did not run: write{path='b'}; git{}",
        try not_run_line(a, code, "x", 1, true, 8),
    );
    // The argument error of the next call, with and without its place and its table.
    try testing.expectEqualStrings(
        "did not run: git{}",
        try not_run_line(a, code, "write: missing required field", 1, false, 8),
    );
    try testing.expectEqualStrings(
        "did not run: git{}",
        try not_run_line(
            a,
            code,
            "[string \"codemode\"]:2: write: the arguments are a table",
            1,
            false,
            8,
        ),
    );
    // Another error: the calls after it are not known.
    try testing.expectEqualStrings("", try not_run_line(a, code, "boom", 1, false, 8));
    // The last call failed: nothing after it.
    try testing.expectEqualStrings("", try not_run_line(a, code, "x", 3, true, 8));
    try testing.expectEqualStrings(
        "did not run: write{path='b'}; 1 more",
        try not_run_line(a, code, "x", 1, true, 1),
    );
    // A loop: the order is not known.
    try testing.expectEqualStrings(
        "",
        try not_run_line(a, "for i = 1, 2 do read{path=i} end", "x", 1, true, 8),
    );
}

test "codemode failure: next_step names applied edits, failed tool, and resume line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const calls = [_]Call{
        .{ .name = "edit", .what = "b.txt", .failed = false, .stmt = 0, .path = "b.txt" },
        .{ .name = "read", .what = "none.txt", .failed = true, .read = true, .stmt = 1 },
    };
    const not_run = [_]Stmt{
        .{ .line = 4, .head = "write{path=\"c.txt\"}", .effect = .write },
    };
    const with_edit = try next_step(a, .{
        .failed = 2,
        .calls = &calls,
        .not_run = &not_run,
        .stopped = 2,
        .edited = &.{"b.txt"},
    });
    try testing.expectEqualStrings(
        "Next step: keep the 1 applied edit (do not replay them); " ++
            "fix the failed read call (signature(\"read\") shows its fields) " ++
            "and resume from line 4 (write{path=\"c.txt\"}).",
        with_edit,
    );

    const lua_err = try next_step(a, .{
        .failed = 0,
        .calls = calls[0..1],
        .not_run = &.{},
        .stopped = 7,
        .edited = &.{},
    });
    try testing.expectEqualStrings("Next step: fix the Lua error at line 7.", lua_err);
}

test "codemode failure: pure data-helper methods stay pure while effectful callbacks and pipes stay write" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src =
        \\local r = tests{packages={"src/a"}}
        \\return { ok=r.ok, names=r.passed_names:filter(function(n) return n:contains("x") end) }
    ;
    const Empty = struct {
        var dummy: u8 = 0;
        const vtable: catalog_module.Catalog.VTable = .{
            .list = list,
            .start = start,
            .wait = wait,
        };
        fn list(_: *anyopaque) []const catalog_module.Tool {
            return &.{};
        }
        fn start(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: catalog_module.StartOptions,
            _: *const std.atomic.Value(bool),
        ) catalog_module.StartError!catalog_module.CallId {
            unreachable;
        }
        fn wait(
            _: *anyopaque,
            _: catalog_module.CallId,
            _: std.mem.Allocator,
        ) error{OutOfMemory}!catalog_module.Result {
            unreachable;
        }
        fn catalog() catalog_module.Catalog {
            return .{ .context = @ptrCast(&dummy), .vtable = &vtable };
        }
    };
    var parser: @import("../lua/parser.zig") = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expect(try parser.parse(src, .{}));
    const stmts = try statements(a, &parser.ast, Empty.catalog());
    try testing.expectEqual(@as(usize, 2), stmts.len);
    try testing.expectEqual(Effect.none, stmts[1].effect);

    const src_eff =
        \\local function mut(p) edit{path=p, find="a", with="b"} end
        \\local r = files{path="src"}
        \\local x = r:all()
        \\local y = r:map(mut)
        \\local z = r:rename("new")
    ;
    try testing.expect(try parser.parse(src_eff, .{}));
    const stmts_eff = try statements(a, &parser.ast, Empty.catalog());
    try testing.expectEqual(@as(usize, 5), stmts_eff.len);
    try testing.expectEqual(Effect.read, stmts_eff[2].effect);
    try testing.expectEqual(Effect.write, stmts_eff[3].effect);
    try testing.expectEqual(Effect.write, stmts_eff[4].effect);
}
test "codemode failure: a list loop is shown back as :map with its own names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { source: []const u8, want: []const u8 }{
        .{
            .source = "local lst = {}\nfor _, n in ipairs{3, 4} do\nlst[#lst + 1] = n\nend\n",
            .want = "line 2 is a for/ipairs loop. Write it xs:map(function(n)",
        },
        .{
            .source = "for _, n in ipairs({3, 4}) do run{cmd=n} end\nfor _, m in ipairs(b) do end",
            .want = "line 1 is a for/ipairs loop (2 loops in this script). " ++
                "Write it ({3, 4}):map(function(n)",
        },
        .{ .source = "for _, f in ipairs(r.files) do end", .want = "r.files:map(function(f)" },
        .{ .source = "for k, v in pairs(t) do end", .want = "Write it t:entries():map(" },
        .{ .source = "return xs:map(function(x) return x end)", .want = "" },
        .{
            .source = "for i = 1, 3 do end\nfor l in string.lines(s) do end",
            .want = "line 1 is a numeric for loop (2 loops in this script). Write it range(1, 3):map(function(i)",
        },
        .{
            .source = "while x < 5 do x = x + 1 end",
            .want = "line 1 is a while loop. Use iterate(init, fn, max), xs:take_while(fn)",
        },
        .{
            .source = "repeat x = x + 1 until x > 5",
            .want = "line 1 is a repeat loop. Use iterate(init, fn, max)",
        },
    };
    for (cases) |case| {
        var parser: @import("../lua/parser.zig") = undefined;
        parser.init(arena);
        defer parser.deinit();
        try testing.expect(try parser.parse(case.source, .{}));
        const got = try loop_note(arena, &parser.ast);
        errdefer std.debug.print("{s}\n", .{got});
        if (case.want.len == 0) try testing.expectEqualStrings("", got);
        try testing.expect(std.mem.find(u8, got, case.want) != null);
    }
}
