//! The name check before a run: a call or a use the run would fail on for sure, found in the
//! parse tree against the globals the run's setup made. It refuses before any call runs, so no
//! half-done effects remain. It finds:
//!   - a call of a global that the globals and the script do not define;
//!   - re.find, re.match, re.gmatch or re.gsub with a literal pattern (and flags) the regex
//!     engine refuses;
//!   - `local x = lines(...)` (or string.lines, string.gmatch, re.gmatch), then `#x` or `x[i]`:
//!     x is an iterator, not a table;
//!   - multi-return unpacking or known-wrong field aliases on single-return built-ins.
//! A script that makes globals at run time (_G, _ENV, load) gets no global-name check. Calls
//! under pcall and xpcall are skipped, as is a local assigned again.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const NodeId = ast_module.NodeId;
const value = @import("../lua/value.zig");
const hint_module = @import("hint.zig");
const regex_call = @import("../regex/call.zig");
const harness_catalog = @import("../harness/catalog.zig");
const route = @import("../subagent/route.zig");
const coord_prompts = @import("../prompts/coordination.zig");
/// Metatable key on `ev.globals` holding the set of codemode built-in/plugin helper names
/// eligible for unambiguous case/punctuation-tolerant dispatch.
pub const DISPATCH_TARGETS_KEY = "__dispatch_targets";

/// Returns true when `c` is punctuation ignored during tolerant tool/MCP dispatch (`-`, `_`, `.`).
fn is_dispatch_punct(c: u8) bool {
    return c == '-' or c == '_' or c == '.';
}

/// Compares `a` and `b` ignoring ASCII case and `-`, `_`, `.`.
/// Returns false when either normalized form is empty.
pub fn normalized_key_eql(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    var matched: usize = 0;
    while (true) {
        while (i < a.len and is_dispatch_punct(a[i])) : (i += 1) {}
        while (j < b.len and is_dispatch_punct(b[j])) : (j += 1) {}
        if (i == a.len and j == b.len) return matched > 0;
        if (i == a.len or j == b.len) return false;
        if (std.ascii.toLower(a[i]) != std.ascii.toLower(b[j])) return false;
        matched += 1;
        i += 1;
        j += 1;
    }
}

fn less_than_str(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub const NameMatch = union(enum) {
    none,
    exact: []const u8,
    unique: []const u8,
    ambiguous: []const []const u8,
};

/// Resolves `query` against `candidates`: exact match first (zero normalization), then a single
/// unambiguous ASCII case/punctuation (`-`, `_`, `.`) match, else `.ambiguous` (sorted) or `.none`.
pub fn resolve_normalized_name(
    arena: Allocator,
    candidates: []const []const u8,
    query: []const u8,
) Allocator.Error!NameMatch {
    for (candidates) |cand| {
        if (std.mem.eql(u8, cand, query)) return .{ .exact = cand };
    }
    var matches: std.ArrayList([]const u8) = .empty;
    for (candidates) |cand| {
        if (!normalized_key_eql(cand, query)) continue;
        const dup = for (matches.items) |prev| {
            if (std.mem.eql(u8, prev, cand)) break true;
        } else false;
        if (!dup) try matches.append(arena, cand);
    }
    if (matches.items.len == 0) return .none;
    if (matches.items.len == 1) return .{ .unique = matches.items[0] };
    std.mem.sort([]const u8, matches.items, {}, less_than_str);
    return .{ .ambiguous = matches.items };
}

pub const TableMatch = union(enum) {
    none,
    unique: value.Value,
    /// Comma-separated sorted list of distinct matching candidate names.
    ambiguous: []const u8,
};

fn same_dispatch_target(a: value.Value, b: value.Value) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .function => a.u.func == b.u.func,
        .table => a.u.t == b.u.t,
        .int => a.u.i == b.u.i,
        .bool => a.u.b == b.u.b,
        else => false,
    };
}

/// Resolves a missed string key `query` by scanning string entries of `keys_tbl` and reading live
/// values from `values_tbl` (which may equal `keys_tbl`). Aliases pointing to the same target
/// value deduplicate to one match; 2+ distinct targets return `.ambiguous` with sorted names.
pub fn resolve_normalized_table(
    arena: Allocator,
    objects: *const value.Objects,
    keys_tbl: value.TableId,
    values_tbl: value.TableId,
    query: []const u8,
) Allocator.Error!TableMatch {
    const Entry = struct { name: []const u8, val: value.Value };
    const t_idx = @backingInt(keys_tbl);
    const keys = objects.tables.items(.keys)[t_idx].items;
    const vals = objects.tables.items(.vals)[t_idx].items;
    var matches: std.ArrayList(Entry) = .empty;
    for (keys, vals) |k, v| {
        if (k.kind != .string or v.kind == .nil) continue;
        const entry_name = value.as_str(objects, k);
        if (!normalized_key_eql(entry_name, query)) continue;
        const live_val = if (keys_tbl == values_tbl)
            v
        else
            value.raw_get_str(objects, values_tbl, entry_name);
        if (live_val.kind == .nil) continue;
        const dup = for (matches.items) |prev| {
            if (same_dispatch_target(prev.val, live_val)) break true;
        } else false;
        if (!dup) try matches.append(arena, .{ .name = entry_name, .val = live_val });
    }
    if (matches.items.len == 0) return .none;
    if (matches.items.len == 1) return .{ .unique = matches.items[0].val };
    const names = try arena.alloc([]const u8, matches.items.len);
    for (matches.items, names) |m, *out| out.* = m.name;
    std.mem.sort([]const u8, names, {}, less_than_str);
    return .{ .ambiguous = try std.mem.join(arena, ", ", names) };
}

/// Resolves a missed bare global name against the codemode dispatch targets attached to `globals`.
pub fn resolve_normalized_global(
    arena: Allocator,
    objects: *const value.Objects,
    globals: value.TableId,
    query: []const u8,
) Allocator.Error!TableMatch {
    const mt = objects.tables.items(.mt)[@backingInt(globals)];
    if (mt == .none) return .none;
    const targets = value.raw_get_str(objects, mt, DISPATCH_TARGETS_KEY);
    if (targets.kind != .table) return .none;
    return resolve_normalized_table(arena, objects, targets.u.t, globals, query);
}

/// The end of the check's error: nothing ran.
pub const PRE_CHECK_NOTE = "no code ran: the check before the run found it";

/// The calls that return an iterator (a function), not a table.
const Maker = enum { lines, @"string.lines", @"string.gmatch", @"re.gmatch" };

/// Built-in bare globals that return a single value (table or string), not multiple values.
const SingleReturn = enum {
    run,
    read,
    grep,
    files,
    symbols,
    check,
    tests,
    git,
    edit,
    write,
    http,
    db,
    transcript,
    help,
    signature,
    contract,
    skill,
    lessons,
    lesson,
    ask_user,
    msg,

    fn is_string(self: SingleReturn) bool {
        return switch (self) {
            .help, .signature => true,
            else => false,
        };
    }

    fn fields_hint(self: SingleReturn) ?[]const u8 {
        return switch (self) {
            .run => "r.ok, r.exit, r.state, r.text, r.tail, r.ms, r.job",
            .read => "r.path, r.first, r.last, r.total, r.lines, r.text|items",
            .grep => "r.rows, r.count, r.more, r.qid, r.paths, r.total, r.text",
            .files, .symbols => "r.rows, r.count, r.total, r.more, r.qid, r.text",
            .db => "r.rows, r.columns, r.count, r.total, r.more, r.qid, r.text",
            .check => "r.ok, r.report, r.items, r.text",
            .tests => "r.ok, r.passed, r.passed_names, r.ran, r.cached, r.failed, " ++
                "r.failures, r.leaks, r.log, r.text",
            else => null,
        };
    }

    fn wrong_field_hint(self: SingleReturn, field: []const u8) ?[]const u8 {
        return switch (self) {
            .run => if (std.meta.stringToEnum(
                enum { stdout, stderr, output, code, status, report },
                field,
            ) != null) "{ok, exit, state, text, tail, ms, job}" else null,
            .read => if (std.meta.stringToEnum(
                enum { body, output, stdout },
                field,
            ) != null) "{path, first, last, total, lines, text|items|content|data}" else null,
            .grep => if (std.meta.stringToEnum(
                enum { matches, hits, files, results, output },
                field,
            ) != null) "{rows, count, more, qid, paths, total, text}" else null,
            .files, .symbols => if (std.meta.stringToEnum(
                enum { results, items, files, data },
                field,
            ) != null) "{rows, count, total, more, qid, text}" else null,
            .db => if (std.meta.stringToEnum(
                enum { results, items, files, data },
                field,
            ) != null) "{rows, columns, count, total, more, qid, text}" else null,
            .check => if (std.meta.stringToEnum(
                enum { output, stdout, stderr, errors, diagnostics },
                field,
            ) != null) "{ok, report, items, text}" else null,
            .tests => if (std.meta.stringToEnum(
                enum { output, stdout, report, tail },
                field,
            ) != null) "{ok, passed, passed_names, ran, cached, failed, failures, leaks, log, text}" else null,
            else => null,
        };
    }
};

/// Namespaced built-in tables whose verb calls (`<ns>.<verb>{...}`) return a single table.
const SingleReturnNs = enum { subagent, workflow, db, http };
/// The names that make globals at run time.
const RuntimeName = enum { _G, _ENV, load };
/// The re functions whose literal pattern the check compiles, with the index of their flags.
const ReFunction = enum {
    find,
    match,
    gmatch,
    gsub,

    /// re.find(s, p, init, flags), re.gmatch(s, p, flags), re.gsub(s, p, repl, n, flags).
    fn flags_at(function: ReFunction) usize {
        return switch (function) {
            .find, .match => 3,
            .gmatch => 2,
            .gsub => 4,
        };
    }
};

/// What a script's own code makes: the globals it assigns and whether it makes globals at
/// run time.
pub const Defined = struct {
    assigned: std.StringHashMapUnmanaged(void) = .empty,
    runtime_names: bool = false,

    pub fn has(defined: *const Defined, name: []const u8) bool {
        return defined.assigned.contains(name);
    }
};

/// The first problem of `tree` with its position (and a hint line where the fix is known), or
/// null. `globals` is the run's global table after its setup; `tool_names` the catalog tools.
pub fn check(
    arena: Allocator,
    tree: *const Ast,
    objects: *const value.Objects,
    globals: value.TableId,
    tool_names: []const []const u8,
) Allocator.Error!?[]const u8 {
    return check_names(arena, tree, objects, globals, tool_names);
}

/// The name problems of `tree`; `check` and a streamed run call it.
pub fn check_names(
    arena: Allocator,
    tree: *const Ast,
    objects: *const value.Objects,
    globals: value.TableId,
    tool_names: []const []const u8,
) Allocator.Error!?[]const u8 {
    const defined = try defined_of(arena, tree);
    const protected = try protected_of(arena, tree);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (protected[index]) continue;
        const id: NodeId = @intCast(index);
        const problem = switch (kind) {
            .call => try call_problem(
                arena,
                tree,
                id,
                &defined,
                .{ .objects = objects, .globals = globals, .tool_names = tool_names },
            ),
            .local_decl => try local_use(arena, tree, id, &defined, protected),
            .assign => try assign_use(arena, tree, id, &defined),
            else => null,
        };
        if (problem) |text| return text;
    }
    return null;
}

pub fn defined_of(arena: Allocator, tree: *const Ast) Allocator.Error!Defined {
    var defined: Defined = .{};
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.full(@intCast(index));
        switch (kind) {
            .assign => for (tree.span_ids(node.list2)) |target| {
                var t = tree.full(target);
                while (t.kind == .index and t.a != 0) t = tree.full(t.a);
                if (t.kind == .global) try defined.assigned.put(arena, tree.name_text(t.name), {});
            },
            .global => {
                if (std.meta.stringToEnum(
                    RuntimeName,
                    tree.name_text(node.name),
                ) != null) defined.runtime_names = true;
                if (node.a != 0) defined.runtime_names = true;
            },
            else => {},
        }
    }
    return defined;
}

pub const ProtectedCall = enum { pcall, xpcall, @"try" };

/// The nodes under the arguments of a pcall, xpcall or try call, function bodies included.
pub fn protected_of(arena: Allocator, tree: *const Ast) Allocator.Error![]bool {
    const count = tree.nodes.len;
    const protected = try arena.alloc(bool, count);
    @memset(protected, false);
    var stack: std.ArrayList(NodeId) = .empty;
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (kind != .call) continue;
        const node = tree.full(@intCast(index));
        const callee = tree.full(node.a);
        if (callee.kind != .global) continue;
        const name = tree.name_text(callee.name);
        _ = std.meta.stringToEnum(ProtectedCall, name) orelse continue;
        for (tree.span_ids(node.list)) |arg| try stack.append(arena, arg);
        // Each node is marked once, so the walk ends within the node count.
        while (stack.pop()) |id| {
            if (id == 0 or protected[id]) continue;
            protected[id] = true;
            const child = tree.full(id);
            switch (child.kind) {
                .function, .local_function => try stack.append(
                    arena,
                    tree.protos.items[@intCast(child.v)].body,
                ),
                else => {},
            }
            for ([_]NodeId{ child.a, child.b, child.c, child.d }) |next| try stack.append(
                arena,
                next,
            );
            for (tree.span_ids(child.list)) |next| try stack.append(arena, next);
            for (tree.span_ids(child.list2)) |next| try stack.append(arena, next);
        }
    }
    return protected;
}

/// The names a call may reach after the run's setup.
const Reach = struct {
    objects: *const value.Objects,
    globals: value.TableId,
    tool_names: []const []const u8,
};

fn call_problem(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    defined: *const Defined,
    reach: Reach,
) Allocator.Error!?[]const u8 {
    const node = tree.full(id);
    assert(node.kind == .call);
    const callee = tree.full(node.a);
    if (callee.kind == .global) {
        if (defined.runtime_names) return null;
        const name = tree.name_text(callee.name);
        if (defined.has(name)) return null;
        const existing = value.raw_get_str(reach.objects, reach.globals, name);
        if (existing.kind != .nil and existing.kind != .table) return null;
        if (route.RemovedCall.parse_global(name)) |removed| {
            return try arena.print(
                "[string \"codemode\"]:{d}: {s}",
                .{ node.line, try route.text(arena, .removed, .{ .removed = removed }) },
            );
        }
        if (existing.kind == .table) {
            const mt = reach.objects.tables.items(.mt)[@backingInt(existing.u.t)];
            const callable = mt != .none and
                value.raw_get_str(reach.objects, mt, "__call").kind != .nil;
            if (!callable) {
                return try arena.print(
                    "[string \"codemode\"]:{d}: attempt to call a table value (global '{s}')",
                    .{ node.line, name },
                );
            }
            return null;
        }
        if (harness_catalog.new_name(name)) |now| {
            return try arena.print(
                "[string \"codemode\"]:{d}: " ++ harness_catalog.RENAMED_REFUSAL,
                .{ node.line, name, now, now },
            );
        }
        switch (try resolve_normalized_global(arena, reach.objects, reach.globals, name)) {
            .none => {},
            .unique => return null,
            .ambiguous => |candidates| {
                return try arena.print(
                    "[string \"codemode\"]:{d}: ambiguous helper '{s}' (matches: {s})",
                    .{ node.line, name, candidates },
                );
            },
        }
        return try arena.print(
            "[string \"codemode\"]:{d}: attempt to call a nil value (global '{s}')",
            .{ node.line, name },
        );
    }
    if (callee.kind == .index and callee.v != 0) {
        const table = tree.full(callee.a);
        if (table.kind == .global) {
            const gname = tree.name_text(table.name);
            const field = tree.str_text(@intCast(callee.v));
            if (std.mem.eql(u8, gname, "db") and !defined.has("db")) {
                return try arena.print(
                    "[string \"codemode\"]:{d}: {s}",
                    .{ node.line, coord_prompts.route.DB_UNIFIED },
                );
            }
            if (std.mem.eql(u8, gname, "subagent") and !defined.has("subagent")) {
                return try arena.print(
                    "[string \"codemode\"]:{d}: subagent.* was removed from codemode; " ++
                        "use workflow.start{{name=..., args=...}} (workflow.catalog{{}} lists " ++
                        "available .zon workflows; use workflow.wait/status/cancel/handoff/list)",
                    .{node.line},
                );
            }
            if (!defined.runtime_names and !defined.has(gname)) {
                const gval = value.raw_get_str(reach.objects, reach.globals, gname);
                switch (gval.kind) {
                    .function => return try arena.print(
                        "[string \"codemode\"]:{d}: " ++
                            "attempt to index a function value (global '{s}')",
                        .{ node.line, gname },
                    ),
                    .table => {
                        const mt = reach.objects.tables.items(.mt)[@backingInt(gval.u.t)];
                        const has_index = mt != .none and
                            value.raw_get_str(reach.objects, mt, "__index").kind != .nil;
                        if (!has_index and
                            value.raw_get_str(reach.objects, gval.u.t, field).kind == .nil)
                        {
                            const avail = try table_string_keys(arena, reach.objects, gval.u.t);
                            if (avail.len > 0) {
                                return try arena.print(
                                    "[string \"codemode\"]:{d}: attempt to call a nil value " ++
                                        "(field '{s}') on '{s}' (available: {s})",
                                    .{ node.line, field, gname, avail },
                                );
                            }
                            return try arena.print(
                                "[string \"codemode\"]:{d}: " ++
                                    "attempt to call a nil value (field '{s}')",
                                .{ node.line, field },
                            );
                        }
                    },
                    else => {},
                }
            }
        }
    }
    return re_problem(arena, tree, node, defined);
}

/// Comma-separated list of up to 12 string keys in `tid` for pre-run missing-field diagnostics.
fn table_string_keys(
    arena: Allocator,
    objects: *const value.Objects,
    tid: value.TableId,
) Allocator.Error![]const u8 {
    const MAX_SHOWN: usize = 12;
    const keys = objects.tables.items(.keys)[@backingInt(tid)].items;
    const vals = objects.tables.items(.vals)[@backingInt(tid)].items;
    var out: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    var total: usize = 0;
    for (keys, vals) |k, v| {
        if (k.kind != .string or v.kind == .nil) continue;
        total += 1;
        if (shown >= MAX_SHOWN) continue;
        if (shown > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, value.as_str(objects, k));
        shown += 1;
    }
    if (total > MAX_SHOWN) try out.appendSlice(arena, ", ...");
    return out.items;
}
/// `re.FN(s, "pattern", ...)` with a literal pattern and literal or absent flags that the regex
/// engine refuses: the error the call would raise, with the pattern.
fn re_problem(
    arena: Allocator,
    tree: *const Ast,
    node: ast_module.Full,
    defined: *const Defined,
) Allocator.Error!?[]const u8 {
    const callee = tree.full(node.a);
    if (callee.kind != .index or callee.v == 0) return null;
    const table = tree.full(callee.a);
    if (table.kind != .global or !std.mem.eql(u8, tree.name_text(table.name), "re") or defined.has(
        "re",
    )) return null;
    const function = std.meta.stringToEnum(
        ReFunction,
        tree.str_text(@intCast(callee.v)),
    ) orelse return null;
    const args = tree.span_ids(node.list);
    if (args.len < 2) return null;
    const pattern_node = tree.full(args[1]);
    if (pattern_node.kind != .string) return null;
    var flags: []const u8 = "";
    const flags_at = function.flags_at();
    if (args.len > flags_at) {
        const flags_node = tree.full(args[flags_at]);
        switch (flags_node.kind) {
            .string => flags = tree.str_text(@intCast(flags_node.v)),
            .nil => {},
            else => return null,
        }
    }
    const pattern = tree.str_text(@intCast(pattern_node.v));
    var result: regex_call.Result = .{};
    defer result.deinit(arena);
    var diagnostics: regex_call.Diagnostics = .{};
    regex_call.run(
        arena,
        .{ .op = 'f', .flags = flags, .pattern = pattern, .s = "" },
        &result,
        &diagnostics,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return try arena.print(
            "[string \"codemode\"]:{d}: re.{t}: \"{f}\": {s}",
            .{
                node.line,
                function,
                std.zig.fmtString(pattern),
                regex_call.describe(e, diagnostics),
            },
        ),
    };
    return null;
}

/// `local x = <an iterator maker or a helper with values>`: the first use of x that the value
/// cannot take.
fn local_use(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    defined: *const Defined,
    protected: []const bool,
) Allocator.Error!?[]const u8 {
    const node = tree.full(id);
    assert(node.kind == .local_decl);
    const vars = tree.span_ids(node.vars);
    const values = tree.span_ids(node.list);
    if (vars.len > 1 and values.len == 1) {
        return multi_return_problem(arena, tree, node.line, values[0], defined);
    }
    if (vars.len != 1 or values.len != 1) return null;
    const variable = vars[0];
    const declared = tree.vars.items[variable];
    if (declared.flags.assigned) return null;
    const call = tree.full(values[0]);
    if (call.kind != .call) return null;
    const callee = tree.full(call.a);
    if (callee.kind == .global) {
        const name = tree.name_text(callee.name);
        if (defined.has(name)) return null;
        if (std.meta.stringToEnum(SingleReturn, name)) |builtin| {
            if (try field_alias_use(arena, tree, variable, builtin, protected)) |problem| {
                return problem;
            }
        }
        // string.lines and the gmatch forms are fields of a library, not globals
        return switch (std.meta.stringToEnum(Maker, name) orelse return null) {
            .lines => |maker| iterator_use(arena, tree, variable, maker),
            else => null,
        };
    }
    if (callee.kind != .index or callee.v == 0) return null;
    const table = tree.full(callee.a);
    if (table.kind != .global) return null;
    const library = tree.name_text(table.name);
    if (defined.has(library)) return null;
    var buffer: [32]u8 = undefined;
    const full = std.mem.print(
        &buffer,
        "{s}.{s}",
        .{ library, tree.str_text(@intCast(callee.v)) },
    ) catch return null;
    return switch (std.meta.stringToEnum(Maker, full) orelse return null) {
        .lines => null,
        else => |maker| iterator_use(arena, tree, variable, maker),
    };
}

/// `a, b = <single-return builtin>{...}`: unpacking 2+ targets from a 1-value call.
fn assign_use(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    defined: *const Defined,
) Allocator.Error!?[]const u8 {
    const node = tree.full(id);
    assert(node.kind == .assign);
    const targets = tree.span_ids(node.list2);
    const values = tree.span_ids(node.list);
    if (targets.len > 1 and values.len == 1) {
        return multi_return_problem(arena, tree, node.line, values[0], defined);
    }
    return null;
}

/// Refuses unpacking multiple values from a single call to a known single-return built-in.
fn multi_return_problem(
    arena: Allocator,
    tree: *const Ast,
    line: i32,
    rhs: NodeId,
    defined: *const Defined,
) Allocator.Error!?[]const u8 {
    const call = tree.full(rhs);
    if (call.kind != .call) return null;
    const callee = tree.full(call.a);
    if (callee.kind == .global) {
        const name = tree.name_text(callee.name);
        if (defined.has(name)) return null;
        const builtin = std.meta.stringToEnum(SingleReturn, name) orelse return null;
        if (builtin.is_string()) {
            return try arena.print(
                "[string \"codemode\"]:{d}: {s}() returns 1 string, not multiple values: " ++
                    "use local s = {s}(...)",
                .{ line, name, name },
            );
        }
        if (builtin.fields_hint()) |fields| {
            return try arena.print(
                "[string \"codemode\"]:{d}: {s}{{}} returns 1 table, not multiple values: " ++
                    "use local r = {s}{{...}} ({s})",
                .{ line, name, name, fields },
            );
        }
        return try arena.print(
            "[string \"codemode\"]:{d}: {s}{{}} returns 1 table, not multiple values: " ++
                "use local r = {s}{{...}}",
            .{ line, name, name },
        );
    }
    if (callee.kind == .index and callee.v != 0) {
        const table = tree.full(callee.a);
        if (table.kind != .global) return null;
        const ns = tree.name_text(table.name);
        if (defined.has(ns)) return null;
        if (std.meta.stringToEnum(SingleReturnNs, ns) == null) return null;
        const verb = tree.str_text(@intCast(callee.v));
        return try arena.print(
            "[string \"codemode\"]:{d}: {s}.{s}{{}} returns 1 table, not multiple values: " ++
                "use local r = {s}.{s}{{...}}",
            .{ line, ns, verb, ns, verb },
        );
    }
    return null;
}

/// First known-wrong alias field read (`r.stdout`, `r.content`, ...) on a single-return result.
fn field_alias_use(
    arena: Allocator,
    tree: *const Ast,
    variable: u32,
    builtin: SingleReturn,
    protected: []const bool,
) Allocator.Error!?[]const u8 {
    const x = tree.name_text(tree.vars.items[variable].name);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (protected[index]) continue;
        if (kind != .index) continue;
        const node = tree.full(@intCast(index));
        if (!reads(tree, node.a, variable) or node.v == 0) continue;
        const field = tree.str_text(@intCast(node.v));
        const hint = builtin.wrong_field_hint(field) orelse continue;
        return try arena.print(
            "[string \"codemode\"]:{d}: {s}.{s}: {t}{{}} result has no field '{s}' (fields: {s})",
            .{ node.line, x, field, builtin, field, hint },
        );
    }
    return null;
}

/// True when `id` reads the local `variable`.
fn reads(tree: *const Ast, id: NodeId, variable: u32) bool {
    if (id == 0) return false;
    const node = tree.full(id);
    return node.kind == .local and node.v == variable;
}

/// The first `#x` or `x[i]` of an iterator.
fn iterator_use(
    arena: Allocator,
    tree: *const Ast,
    variable: u32,
    maker: Maker,
) Allocator.Error!?[]const u8 {
    const x = tree.name_text(tree.vars.items[variable].name);
    const m = @tagName(maker);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.full(@intCast(index));
        const length = kind == .unary and node.op == .len and reads(tree, node.a, variable);
        const indexed = kind == .index and reads(tree, node.a, variable) and node.v == 0;
        if (!length and !indexed) continue;
        const use = if (length) try arena.print("#{s}", .{x}) else try arena.print(
            "{s}[...]",
            .{x},
        );
        return try arena.print("[string \"codemode\"]:{d}: {s}: {s}(...) returns an iterator (a " ++
            "function), not a table" ++
            "\nhint: collect it first: local {s} = {{}}; for v in {s}(...) do {s}[#{s} + 1] = v " ++
            "end; then #{s} and {s}[i] work. Or loop once: for v in {s}(...) do ... end.", .{
            node.line,
            use,
            m,
            x,
            m,
            x,
            x,
            x,
            x,
            m,
        });
    }
    return null;
}

const testing = std.testing;
const Parser = @import("../lua/parser.zig");

fn test_check_source(arena: Allocator, parser: *Parser, source: []const u8) !?[]const u8 {
    try testing.expect(try parser.parse(source, .{}));
    var objects = try value.Objects.init(arena);
    const globals = try value.new_table(&objects, arena, 0, .none);
    const dummy = value.bool_value(true);
    for ([_][]const u8{
        "run",     "read",   "grep",     "files",      "symbols", "db",        "tests",    "git",
        "edit",    "write",  "http",     "transcript", "help",    "signature", "contract", "skill",
        "lessons", "lesson", "ask_user", "msg",        "wait",    "subagent",  "workflow", "check",
        "pcall",   "xpcall", "try",      "text",       "f",
    }) |name| {
        try value.raw_set_str(&objects, arena, globals, name, dummy);
    }
    return check(arena, &parser.ast, &objects, globals, &.{});
}

test "codemode name_check: multi-return unpacking of single-return built-ins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    // Rejected: local_decl and assign unpacking single-return built-ins.
    const r1 = (try test_check_source(arena, &parser, "local ok, rep = run{cmd='x'}")).?;
    try testing.expect(std.mem.find(u8, r1, "run{} returns 1 table, not multiple values") != null);
    const r2 = (try test_check_source(arena, &parser, "local a, b; a, b = run{cmd='x'}")).?;
    try testing.expect(std.mem.find(u8, r2, "run{} returns 1 table, not multiple values") != null);
    const r3 = (try test_check_source(arena, &parser, "local a, b = workflow.status{}")).?;
    try testing.expect(std.mem.find(u8, r3, "workflow.status{} returns 1 table") != null);
    const r4 = (try test_check_source(arena, &parser, "local a, b = help('run')")).?;
    try testing.expect(std.mem.find(u8, r4, "help() returns 1 string") != null);
    const r5 = (try test_check_source(arena, &parser, "local a, b = workflow.list{}")).?;
    try testing.expect(std.mem.find(u8, r5, "workflow.list{} returns 1 table") != null);
    const r6 = (try test_check_source(arena, &parser, "local ok, rep = check{}")).?;
    try testing.expect(
        std.mem.find(u8, r6, "check{} returns 1 table, not multiple values") != null,
    );

    // Allowed: single target, pcall, and shadowed globals.
    try testing.expectEqual(@as(?[]const u8, null), try test_check_source(
        arena,
        &parser,
        "local r = run{cmd='x'} local c = check{} local ok2, res = pcall(run, {cmd='x'})",
    ));
    try testing.expectEqual(@as(?[]const u8, null), try test_check_source(
        arena,
        &parser,
        "run = f; local a, b = run{}",
    ));
}

test "codemode name_check: the expression of try(expr) is a protected one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    const bare = "local r = read{path='a'}; return r.body";
    try testing.expect(try test_check_source(arena, &parser, bare) != null);
    const guarded = "local r = read{path='a'}; return try(r.body)";
    try testing.expectEqual(@as(?[]const u8, null), try test_check_source(arena, &parser, guarded));

    try testing.expect(try parser.parse("try(read{path='a'}) read{path='b'}", .{}));
    const protected = try protected_of(arena, &parser.ast);
    var calls: u32 = 0;
    var kept: u32 = 0;
    for (parser.ast.nodes.items(.kind), protected) |kind, is_protected| {
        if (kind != .call) continue;
        calls += 1;
        kept += @intFromBool(is_protected);
    }
    // the read under try, not the try call and not the second read
    try testing.expectEqual(@as(u32, 3), calls);
    try testing.expectEqual(@as(u32, 1), kept);
}

test "codemode name_check: known-wrong alias field reads on single-return locals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local r = run{cmd='x'}; text(r.stdout)")).?,
        "r.stdout: run{} result has no field 'stdout'",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local r = read{path='a'}; text(r.body)")).?,
        "r.body: read{} result has no field 'body'",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local g = grep{pattern='x'}; text(g.matches)")).?,
        "g.matches: grep{} result has no field 'matches'",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local q = files{path='.'}; text(q.results)")).?,
        "q.results: files{} result has no field 'results'",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local t = tests{}; text(t.output)")).?,
        "t.output: tests{} result has no field 'output'",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local c = check{}; text(c.stdout)")).?,
        "c.stdout: check{} result has no field 'stdout'",
    ) != null);

    // Allowed: valid fields, method calls, reassigned locals, pcall-protected reads.
    try testing.expect(std.mem.find(
        u8,
        (try test_check_source(arena, &parser, "local d = db{from='runs'}; text(d.results)")).?,
        "d.results: db{} result has no field 'results'",
    ) != null);
    try testing.expectEqual(@as(?[]const u8, null), try test_check_source(
        arena,
        &parser,
        "local r = run{cmd='x'}; text(r.tail); local _ = r:match('x'); " ++
            "local r2 = run{cmd='x'}; r2 = {}; text(r2.stdout); " ++
            "local r3 = read{path='a'}; pcall(function() return r3.body end); " ++
            "local d = db{from='runs'}; text(d.total); " ++
            "local s = symbols{kind='refs', name='x'}; text(s.total); " ++
            "local f = files{path='.'}; text(f.total)",
    ));
}

test "codemode name_check: function indexing, non-callable tables, and missing fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();

    var objects = try value.Objects.init(arena);
    const globals = try value.new_table(&objects, arena, 0, .none);
    const dummy_fn = value.func_value(try objects.new_native(arena, .{
        .builtin = struct {
            fn f(
                _: *value.Eval,
                _: []const value.Value,
                _: value.FuncId,
            ) value.Error![]const value.Value {
                return &.{};
            }
        }.f,
        .name = "dummy",
    }));
    // Bare function global: `read`
    try value.raw_set_str(&objects, arena, globals, "read", dummy_fn);
    // Non-callable namespace table: `workflow` with `start`, `run`
    const wf_tbl = try value.new_table(&objects, arena, 0, .none);
    try value.raw_set_str(&objects, arena, wf_tbl, "start", dummy_fn);
    try value.raw_set_str(&objects, arena, wf_tbl, "run", dummy_fn);
    try value.raw_set_str(&objects, arena, globals, "workflow", value.table_value(wf_tbl));
    // Callable namespace table: `db` with `__call` and `query`
    const http_tbl = try value.new_table(&objects, arena, 0, .none);
    const http_mt = try value.new_table(&objects, arena, 0, .none);
    try value.raw_set_str(&objects, arena, http_mt, "__call", dummy_fn);
    objects.tables.items(.mt)[@backingInt(http_tbl)] = http_mt;
    try value.raw_set_str(&objects, arena, http_tbl, "get", dummy_fn);
    try value.raw_set_str(&objects, arena, globals, "http", value.table_value(http_tbl));
    // Indexing a built-in function fails pre-run.
    try testing.expect(try parser.parse("read.file{path='a.zig'}", .{}));
    const e1 = (try check(arena, &parser.ast, &objects, globals, &.{})).?;
    try testing.expect(
        std.mem.find(u8, e1, "attempt to index a function value (global 'read')") != null,
    );

    // Calling a non-callable namespace table fails pre-run.
    try testing.expect(try parser.parse("workflow{name='x'}", .{}));
    const e2 = (try check(arena, &parser.ast, &objects, globals, &.{})).?;
    try testing.expect(
        std.mem.find(u8, e2, "attempt to call a table value (global 'workflow')") != null,
    );

    // Calling a missing field on a namespace table fails pre-run with available fields.
    try testing.expect(try parser.parse("workflow.bogus{}", .{}));
    const e3 = (try check(arena, &parser.ast, &objects, globals, &.{})).?;
    try testing.expect(std.mem.find(u8, e3, "attempt to call a nil value (field 'bogus')") != null);
    try testing.expect(std.mem.find(u8, e3, "available: start, run") != null);

    // Callable table (`http{}` and `http.get{}`) and valid verb (`workflow.start{}`) pass.
    try testing.expect(try parser.parse("http{}; http.get{}; workflow.start{}", .{}));
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check(arena, &parser.ast, &objects, globals, &.{}),
    );
    // Dot-call `db.query{}` refuses pre-run with direct `db{...}` hint.
    try testing.expect(try parser.parse("db.query{sql='SELECT 1'}", .{}));
    const e_dbq = (try check(arena, &parser.ast, &objects, globals, &.{})).?;
    try testing.expect(std.mem.find(u8, e_dbq, "db is a function") != null);
    // Script-mutated table field (`workflow.custom = ...; workflow.custom()`) is not refused.
    try testing.expect(
        try parser.parse("workflow.custom = function() end; workflow.custom()", .{}),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try check(arena, &parser.ast, &objects, globals, &.{}),
    );
}
