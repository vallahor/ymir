//! The note under a runtime type error that ends the run: what the failing value is, where its
//! variable got it (the statement that set it: a call's result, a parameter, a loop variable),
//! and the source line with a caret under the expression. All of it is found when the error
//! happens, from the AST and the running frame's values: the hot path keeps no origin per value
//! or per local. Inside pcall or xpcall no note is made; the note joins the message only when
//! the error ends the run (`with_note`).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");
const eval_ast = @import("eval_ast.zig");
const eval = @import("eval.zig");

const Value = value.Value;
const NodeId = ast.NodeId;
const Code = eval_ast.Code;
const Eval = eval.Eval;
const Error = eval.Error;
const Out = std.ArrayList(u8);

/// The named fields a table description lists.
pub const FIELDS_MAX = 8;
/// A source line longer than this is not quoted.
pub const LINE_MAX = 160;
/// An expression whose text is longer than this is not named.
pub const EXPR_MAX = 60;
/// The nested fields and parentheses an expression's text or value is read through.
pub const DEPTH_MAX = 16;
/// A string constant longer than this is not quoted.
pub const STRING_MAX = 20;
/// A name this many edits from another is a likely misspelling.
pub const NEAR_EDITS = 2;
/// Shorter names are not compared.
pub const NEAR_NAME_MIN = 3;
/// Longer names are not compared.
const NAME_MAX = 64;

pub const Note = struct {
    text: []const u8 = "",
    /// The error message the note belongs to.
    for_err: []const u8 = "",
};

/// A runtime error for an operation on a value of the wrong type: `v` is the value, `id` the
/// expression that gave it (0: none).
pub fn type_errorf(
    ev: *Eval,
    line: i32,
    id: NodeId,
    v: Value,
    comptime format: []const u8,
    args: anytype,
) Error {
    @branchHint(.cold);
    const e = eval.rt_errorf(ev, line, format, args);
    if (e == error.LuaError and ev.notes and ev.protected == 0) try make(ev, line, id, v, false);
    return e;
}

/// A runtime error for a method call x:m() whose method is not a function: `id` is the call;
/// the note names x and what it has.
pub fn method_errorf(
    ev: *Eval,
    line: i32,
    id: NodeId,
    v: Value,
    comptime format: []const u8,
    args: anytype,
) Error {
    @branchHint(.cold);
    const e = eval.rt_errorf(ev, line, format, args);
    if (e == error.LuaError and ev.notes and ev.protected == 0) try make(ev, line, id, v, true);
    return e;
}

/// A builtin's argument `argi` failed (store(k, f)): the note names it, found as the argument
/// of the only call of `callee` on the current line. Call it after the error is set.
pub fn call_arg(ev: *Eval, callee: []const u8, argi: usize, v: Value) Allocator.Error!void {
    if (!ev.notes or ev.protected > 0 or ev.cs.top == .none or ev.code == .none) return;
    const c = ev.cur();
    const line = eval.current_line(ev);
    var arg: NodeId = 0;
    for (1..c.nodes.len) |idx| {
        const n = eval_ast.full(c, @intCast(idx));
        if (n.kind != .call or n.line != line or n.list.len <= argi) continue;
        if (!std.mem.eql(u8, try expr_text(ev.arena, c, n.a), callee)) continue;
        // Two such calls on the line: which one failed is not known.
        if (arg != 0) return;
        arg = eval_ast.kids(c, n.list)[argi];
    }
    if (arg != 0) try make(ev, line, arg, v, false);
}

/// The run's error text: the message, and its note when the note is the message's.
pub fn with_note(ev: *Eval, msg: []const u8) Allocator.Error![]const u8 {
    if (ev.note.text.len == 0 or !std.mem.eql(u8, msg, ev.note.for_err)) return msg;
    return std.mem.concat(ev.arena, u8, &.{ msg, "\n", ev.note.text });
}

fn make(ev: *Eval, line: i32, id: NodeId, v: Value, method: bool) Allocator.Error!void {
    ev.note = .{};
    if (id == 0 or ev.cs.top == .none or ev.code == .none or ev.err.kind != .string) return;
    const c = ev.cur();
    const arena = ev.arena;
    var w: Out = .empty;
    if (method) {
        try describe_method(ev, &w, id);
    } else {
        try describe_value(ev, &w, id, v);
    }
    const root = root_var(c, if (method) eval_ast.full(c, id).a else id);
    if (root != 0) try describe_origin(ev, &w, root, line, 0, if (root == id) v else null);
    const msg = try arena.dupe(u8, value.as_str(&ev.o, ev.err));
    if (!method) {
        const fix = try slip_fix(ev, line, id, v, msg);
        if (fix.len > 0) try w.print(arena, "hint: {s}\n", .{fix});
    }
    if (w.items.len == 0) return; // nothing known beyond the message
    const follow = if (std.mem.find(u8, msg, "attempt to index") != null)
        ".[:"
    else if (std.mem.find(u8, msg, "attempt to call") != null)
        "({\"'"
    else
        "";
    try source_line(arena, &w, c, line, id, follow);
    ev.note = .{ .text = std.mem.trimEnd(u8, w.items, "\n"), .for_err = msg };
}

/// "r.items is nil: r has no field 'items'; r has fields path, text" (one line).
fn describe_value(ev: *Eval, w: *Out, id: NodeId, v: Value) Allocator.Error!void {
    const c = ev.cur();
    const arena = ev.arena;
    const n = eval_ast.full(c, id);
    const name = try expr_text(arena, c, id);
    if (name.len == 0) return;
    switch (n.kind) {
        .call, .method_call => return w.print(
            arena,
            "{s} returned {s}\n",
            .{ name, try value_desc(arena, ev, v) },
        ),
        .local, .upvalue, .global => return, // the message names it and its type
        else => {},
    }
    try w.print(arena, "{s} is {s}", .{ name, try value_desc(arena, ev, v) });
    if (n.kind == .index) {
        const obj = try expr_text(arena, c, n.a);
        const t = peek(ev, n.a, 0);
        const k = peek(ev, n.b, 0);
        if (t != null and k != null and t.?.kind == .table and obj.len > 0) {
            if (v.kind == .nil) {
                if (k.?.kind == .string) {
                    const key = value.as_str(&ev.o, k.?);
                    try w.print(arena, ": {s} has no field '{s}'", .{ obj, key });
                    const near = nearest_key(ev, t.?.u.t, key);
                    if (near.len > 0) try w.print(arena, " (did you mean '{s}'?)", .{near});
                } else if (k.?.kind == .int) {
                    try w.print(arena, ": {s} has no entry {d}", .{ obj, k.?.u.i });
                }
            }
            try w.print(arena, "; {s} {s}", .{ obj, try table_desc(arena, ev, t.?.u.t) });
        } else if (t != null and obj.len > 0 and t.?.kind != .table) {
            try w.print(arena, "; {s} is {s}", .{ obj, try value_desc(arena, ev, t.?) });
        }
    }
    try w.append(arena, '\n');
}

/// x:m() where x.m is not a function: "s is a string: string.strip does not exist", or the
/// table's fields (one line).
fn describe_method(ev: *Eval, w: *Out, id: NodeId) Allocator.Error!void {
    const c = ev.cur();
    const arena = ev.arena;
    const n = eval_ast.full(c, id);
    assert(n.kind == .method_call);
    const obj = try expr_text(arena, c, n.a);
    if (obj.len == 0) return;
    const x = peek(ev, n.a, 0) orelse return;
    const m = eval_ast.name_text(c, n.name);
    switch (x.kind) {
        .string => try w.print(arena, "{s} is a string: string.{s} does not exist", .{ obj, m }),
        .table => {
            try w.print(arena, "{s} has no method '{s}'", .{ obj, m });
            const near = nearest_key(ev, x.u.t, m);
            if (near.len > 0) try w.print(arena, " (did you mean '{s}'?)", .{near});
            try w.print(arena, "; {s} {s}", .{ obj, try table_desc(arena, ev, x.u.t) });
        },
        else => return,
    }
    try w.append(arena, '\n');
}

/// "r is nil: the result of s:find(...) at line 3 (no match)" (one line), for the variable at the
/// root of the failing expression (`v`: its value when known); when it was set from another
/// variable or field, that value and its origin too (one level: `depth` 0 or 1).
fn describe_origin(
    ev: *Eval,
    w: *Out,
    root: NodeId,
    line: i32,
    depth: u32,
    v: ?Value,
) Allocator.Error!void {
    assert(depth <= 1);
    const c = ev.cur();
    const arena = ev.arena;
    const n = eval_ast.full(c, root);
    const name = eval_ast.name_text(c, n.name);
    var variable: u32 = 0;
    switch (n.kind) {
        .local => variable = @intCast(n.v),
        .upvalue => {
            const p = eval_ast.proto_of(c, ev.o.funcs.items(.proto)[@backingInt(ev.cs.func)]);
            if (n.v >= p.upvals.len) return;
            variable = c.tree.upvals.items[p.upvals.start + @as(u32, @intCast(n.v))].variable;
            if (variable == 0) return;
        },
        else => {},
    }
    const o = find_origin(c, variable, if (variable == 0) n.name else 0, line);
    if (o.kind == .func or (o.kind == .none and variable != 0)) return;
    const x = v orelse peek(ev, root, 0);
    try w.print(
        arena,
        "{s} is {s}: ",
        .{ name, if (x) |known| try value_desc(arena, ev, known) else "set" },
    );
    switch (o.kind) {
        .none => {
            if (x) |known| {
                switch (known.kind) {
                    .nil => {
                        try w.appendSlice(arena, "never set in this script");
                        const near = nearest_global(ev, c, name);
                        if (near.len > 0) try w.print(arena, " (did you mean '{s}'?)", .{near});
                    },
                    .function => try w.appendSlice(
                        arena,
                        "a built-in function (call it directly, not via .field)",
                    ),
                    .table => try w.appendSlice(arena, "a built-in table"),
                    else => try w.appendSlice(arena, "a built-in global"),
                }
            } else {
                try w.appendSlice(arena, "never set in this script");
                const near = nearest_global(ev, c, name);
                if (near.len > 0) try w.print(arena, " (did you mean '{s}'?)", .{near});
            }
        },
        .value => {
            const r = eval_ast.full(c, o.rhs);
            if (r.kind == .call or r.kind == .method_call) {
                const callee = try expr_text(arena, c, if (r.kind == .call) r.a else o.rhs);
                try w.print(arena, "the result of {s} at line {d}", .{ callee, o.line });
                if (o.pos > 0) try w.print(arena, " (its value {d})", .{o.pos + 1});
                const why = nil_reason(c, r);
                if (x != null and x.?.kind == .nil and why.len > 0) try w.print(
                    arena,
                    " ({s})",
                    .{why},
                );
            } else {
                const s = try expr_text(arena, c, o.rhs);
                if (s.len == 0) {
                    try w.print(arena, "set at line {d}", .{o.line});
                } else {
                    try w.print(arena, "set at line {d} to {s}\n", .{ o.line, s });
                    const from = root_var(c, o.rhs);
                    if (depth > 0 or from == 0 or eval_ast.field(c, from, .name) == n.name) return;
                    if (peek(ev, o.rhs, 0)) |rv| try describe_value(ev, w, o.rhs, rv);
                    return describe_origin(ev, w, from, o.line, depth + 1, null);
                }
            }
        },
        .empty => try w.print(arena, "declared at line {d} without a value", .{o.line}),
        .param => try w.print(
            arena,
            "parameter {d} of the function at line {d}",
            .{ o.pos + 1, o.line },
        ),
        .loop => try w.print(arena, "a loop variable of the for at line {d}", .{o.line}),
        .func => unreachable,
    }
    try w.append(arena, '\n');
}

/// The fix of a common slip that the failing value proves (one line, "" when none): a list read
/// from 0, # of a table with named fields only, a table joined with .., a string method on nil.
fn slip_fix(
    ev: *Eval,
    line: i32,
    id: NodeId,
    v: Value,
    msg: []const u8,
) Allocator.Error![]const u8 {
    const c = ev.cur();
    const arena = ev.arena;
    const n = eval_ast.full(c, id);
    const x = try expr_text(arena, c, id);
    if (v.kind == .nil) {
        const fix = try zero_index_fix(ev, id);
        if (fix.len > 0) return fix;
        if (n.kind == .local) {
            // local first = t[0]; first.path
            const o = find_origin(c, @intCast(n.v), 0, line);
            if (o.kind == .value and c.nodes.items(.kind)[o.rhs] == .index) {
                const from = try zero_index_fix(ev, o.rhs);
                if (from.len > 0) return from;
            }
        }
        // s:match(...) where s is nil: the method is a string function
        if (x.len == 0 or std.mem.find(u8, msg, "attempt to index a nil value") == null) return "";
        const lib = value.raw_get_str(&ev.o, ev.globals, "string");
        for (1..c.nodes.len) |idx| {
            const m = eval_ast.full(c, @intCast(idx));
            if (m.kind != .method_call or m.line != line or m.a != id) continue;
            const name = eval_ast.name_text(c, m.name);
            if (lib.kind != .table) return "";
            if (value.raw_get_str(&ev.o, lib.u.t, name).kind != .function) return "";
            if (n.kind == .call) {
                // text(x):sub(1, 9): text and print return nothing, the method was meant inside
                const f = try expr_text(arena, c, n.a);
                const printer = std.mem.eql(u8, f, "text") or std.mem.eql(u8, f, "print");
                if (!printer or n.list.len != 1) return "";
                var arg = try expr_text(arena, c, eval_ast.kids(c, n.list)[0]);
                if (arg.len == 0) arg = "...";
                return arena.print(
                    "{s} returns nothing: call the method inside it, {s}({s}:{s}(...))",
                    .{ f, f, arg, name },
                );
            }
            return arena.print(
                "{s} is nil, not a string: guard it, if {s} then ... {s}:{s}(...) ... end, " ++
                    "or write ({s} or \"\"):{s}(...)",
                .{ x, x, x, name, x, name },
            );
        }
        if (try match_index_fix(arena, c, n, line)) |mfix| return mfix;
        return "";
    }
    if (v.kind != .table or x.len == 0) return "";
    const i = @backingInt(v.u.t);
    if (ev.o.tables.items(.meta)[i] == .text) return "";
    if (std.mem.find(u8, msg, "attempt to concatenate") == null) return "";
    const arr = ev.o.tables.items(.arr)[i].items;
    var list = arr.len > 0;
    for (arr) |e| {
        if (e.kind != .string and e.kind != .int and e.kind != .float) list = false;
    }
    if (list and ev.o.tables.items(.keys)[i].items.len == 0) return arena.print(
        "{s} is a list: .. joins text, table.concat({s}, \", \") joins its entries",
        .{ x, x },
    );
    return arena.print("{s} is a table: .. joins text, json.encode({s}) gives its text", .{ x, x });
}
/// `re.match(...)[1]` or `local m = re.match(...); m[1]` where the match returned nil:
/// remind that match returns string capture(s), not a table.
fn match_index_fix(
    arena: Allocator,
    c: *const Code,
    n: ast.Full,
    line: i32,
) Allocator.Error!?[]const u8 {
    const call_node: ast.Full = switch (n.kind) {
        .call, .method_call => n,
        .local => blk: {
            const o = find_origin(c, @intCast(n.v), 0, line);
            if (o.kind != .value) return null;
            const rhs = eval_ast.full(c, o.rhs);
            if (rhs.kind != .call and rhs.kind != .method_call) return null;
            break :blk rhs;
        },
        else => return null,
    };
    const callee_name = if (call_node.kind == .method_call)
        eval_ast.name_text(c, call_node.name)
    else
        try expr_text(arena, c, call_node.a);
    const is_match = std.mem.eql(u8, callee_name, "re.match") or
        std.mem.eql(u8, callee_name, "string.match") or
        (call_node.kind == .method_call and std.mem.eql(u8, callee_name, "match"));
    if (!is_match) return null;
    return try arena.print(
        "{s} returns string capture(s) or nil, not a table: assign `local c1, c2 = ...` " ++
            "(and guard nil) instead of indexing [1]",
        .{callee_name},
    );
}

/// t[0] that is nil: a list read from 0, or # of a table with named fields only (0).
fn zero_index_fix(ev: *Eval, id: NodeId) Allocator.Error![]const u8 {
    const c = ev.cur();
    const arena = ev.arena;
    const n = eval_ast.full(c, id);
    if (n.kind != .index) return "";
    const t = peek(ev, n.a, 0) orelse return "";
    const k = peek(ev, n.b, 0) orelse return "";
    const obj = try expr_text(arena, c, n.a);
    if (t.kind != .table or k.kind != .int or k.u.i != 0 or obj.len == 0) return "";
    if (value.raw_get(&ev.o, t.u.t, k).kind != .nil) return "";
    if (value.raw_len(&ev.o, t.u.t) > 0) return arena.print(
        "Lua lists start at 1: {s}[1] is the first entry, {s}[#{s}] the last " ++
            "(for i = 1, #{s} do)",
        .{ obj, obj, obj, obj },
    );
    const i = @backingInt(t.u.t);
    for (ev.o.tables.items(.keys)[i].items, ev.o.tables.items(.vals)[i].items) |key, val| {
        if (key.kind == .string and val.kind != .nil) return arena.print(
            "{s} has named fields only, so #{s} is 0: for k, v in pairs({s}) do ... end " ++
                "visits them",
            .{ obj, obj, obj },
        );
    }
    return "";
}

/// What a nil result of a well-known call means.
const NIL_REASONS = std.StaticStringMap([]const u8).initComptime(.{
    .{ "find", "no match" },
    .{ "match", "no match" },
    .{ "load", "nothing stored under that key" },
    .{ "tonumber", "not a number" },
    .{ "open", "the file did not open" },
});

fn nil_reason(c: *const Code, call: ast.Full) []const u8 {
    var name: []const u8 = "";
    if (call.kind == .method_call) {
        name = eval_ast.name_text(c, call.name);
    } else {
        const g = eval_ast.full(c, call.a);
        switch (g.kind) {
            .global => name = eval_ast.name_text(c, g.name),
            .index => {
                const k = eval_ast.full(c, g.b);
                if (k.kind == .string) name = eval_ast.str_text(c, @intCast(k.v));
            },
            else => {},
        }
    }
    return NIL_REASONS.get(name) orelse "";
}

/// ">    4 | text(r.items[1])" and a caret line under the expression when its text is found on
/// the line. Codemode's own excerpt leaves the line to this note when the note has it.
fn source_line(
    arena: Allocator,
    w: *Out,
    c: *const Code,
    line: i32,
    id: NodeId,
    follow: []const u8,
) Allocator.Error!void {
    if (line < 1) return;
    const src = c.tree.source;
    var at: i32 = 1;
    var start: usize = 0;
    while (at < line) : (at += 1) {
        const i = std.mem.findScalar(u8, src[start..], '\n') orelse return;
        start += i + 1;
    }
    var text = src[start..];
    if (std.mem.findScalar(u8, text, '\n')) |i| text = text[0..i];
    text = std.mem.trimEnd(u8, text, " \t\r");
    if (text.len > LINE_MAX or std.mem.trim(u8, text, " \t\r\n").len == 0) return;
    try w.print(arena, "> {d:>4} | {s}\n", .{ @as(u32, @intCast(line)), text });
    const n = eval_ast.full(c, id);
    const what = switch (n.kind) {
        .call => try expr_text(arena, c, n.a),
        .method_call => try arena.print(
            "{s}:{s}",
            .{ try expr_text(arena, c, n.a), eval_ast.name_text(c, n.name) },
        ),
        else => try expr_text(arena, c, id),
    };
    if (what.len == 0) return;
    const col = find_use(text, what, follow) orelse return;
    try w.appendSlice(arena, "       | ");
    for (text[0..col]) |b| try w.append(arena, if (b == '\t') '\t' else ' ');
    try w.appendNTimes(arena, '^', what.len);
    try w.append(arena, '\n');
}

fn is_word(b: u8) bool {
    return b == '_' or std.ascii.isAlphanumeric(b);
}

/// Where `what` stands in `text` as a whole expression: the first place followed by a byte of
/// `follow` (the operation: a call's '(' after a callee, an index's '.' or '[' after a table),
/// else the first place; null when none.
fn find_use(text: []const u8, what: []const u8, follow: []const u8) ?usize {
    assert(what.len > 0);
    var first: ?usize = null;
    var from: usize = 0;
    while (from < text.len) {
        const i = std.mem.find(u8, text[from..], what) orelse break;
        const at = from + i;
        const end = at + what.len;
        from = at + 1;
        if (at > 0 and (is_word(
            text[at - 1],
        ) or text[at - 1] == '.' or text[at - 1] == ':')) continue;
        if (end < text.len and is_word(text[end - 1]) and is_word(text[end])) continue;
        if (first == null) first = at;
        const rest = std.mem.trimStart(u8, text[end..], " ");
        if (follow.len > 0 and rest.len > 0 and std.mem.findScalar(
            u8,
            follow,
            rest[0],
        ) != null) return at;
    }
    return first;
}

const OriginKind = enum(u8) {
    none,
    /// rhs: the expression it was set from (pos: its place in a multi-value call).
    value,
    /// A local declared without a value.
    empty,
    param,
    loop,
    func,
};

const Origin = struct {
    kind: OriginKind = .none,
    rhs: NodeId = 0,
    line: i32 = 0,
    pos: usize = 0,
};

fn take(best: *Origin, o: Origin, line: i32) void {
    if (best.kind == .none) {
        best.* = o;
        return;
    }
    const before = o.line <= line;
    const best_before = best.line <= line;
    if (before and (!best_before or o.line >= best.line)) {
        best.* = o;
    } else if (!before and !best_before and o.line < best.line) {
        best.* = o;
    }
}

fn value_at(c: *const Code, vals: []const NodeId, i: usize, line: i32) Origin {
    if (i < vals.len) return .{ .kind = .value, .rhs = vals[i], .line = line };
    if (vals.len > 0) {
        const last = vals[vals.len - 1];
        const k = c.nodes.items(.kind)[last];
        if (k == .call or k == .method_call) return .{
            .kind = .value,
            .rhs = last,
            .line = line,
            .pos = i - vals.len + 1,
        };
    }
    return .{ .kind = .empty, .line = line };
}

/// The statement that set local `variable` (or global `name` when `variable` is 0) last before
/// `line`, else the first one after it.
fn find_origin(c: *const Code, variable: u32, name: ast.NameId, line: i32) Origin {
    var best: Origin = .{};
    const s = c.nodes;
    for (1..s.len) |idx| {
        const n = eval_ast.full(c, @intCast(idx));
        switch (n.kind) {
            .local_decl => {
                if (variable == 0) continue;
                for (c.tree.span_ids(n.vars), 0..) |v, i| {
                    if (v == variable) take(
                        &best,
                        value_at(c, eval_ast.kids(c, n.list), i, n.line),
                        line,
                    );
                }
            },
            .assign => {
                for (eval_ast.kids(c, n.list2), 0..) |t, i| {
                    const tk = s.items(.kind)[t];
                    const hit = if (variable != 0)
                        tk == .local and eval_ast.field(c, t, .v) == variable
                    else
                        tk == .global and eval_ast.field(c, t, .a) == 0 and eval_ast.field(
                            c,
                            t,
                            .name,
                        ) == name;
                    if (hit) take(&best, value_at(c, eval_ast.kids(c, n.list), i, n.line), line);
                }
            },
            .num_for, .gen_for => {
                if (variable == 0) continue;
                for (c.tree.span_ids(n.vars)) |v| {
                    if (v == variable) take(&best, .{ .kind = .loop, .line = n.line }, line);
                }
            },
            .local_function => {
                const vars = c.tree.span_ids(n.vars);
                if (variable != 0 and vars.len > 0 and vars[0] == variable) take(
                    &best,
                    .{ .kind = .func, .line = n.line },
                    line,
                );
            },
            else => {},
        }
    }
    if (variable != 0 and best.kind == .none) {
        for (c.tree.protos.items[1..]) |p| {
            for (c.tree.span_ids(p.params), 0..) |v, i| {
                if (v == variable) return .{ .kind = .param, .line = p.line, .pos = i };
            }
        }
    }
    return best;
}

/// The variable a chain of fields starts from (r in r.items[1].path); 0: none.
fn root_var(c: *const Code, id: NodeId) NodeId {
    var x = id;
    for (0..DEPTH_MAX) |_| {
        const n = eval_ast.full(c, x);
        switch (n.kind) {
            .local, .upvalue => return x,
            .global => return if (n.a == 0) x else 0,
            .index, .paren => x = n.a,
            else => return 0,
        }
    }
    return 0;
}

/// A table whose fields a note reads: no engine tag that computes them.
fn plain_table(ev: *const Eval, t: value.TableId, text_too: bool) bool {
    return switch (ev.o.tables.items(.meta)[@backingInt(t)]) {
        .none, .array, .object => true,
        .text => text_too,
        .handle, .page => false,
    };
}

/// An expression's value read without running anything (variables, constants, fields of plain
/// tables); null for anything else (a call, a tagged table, a value still pending).
fn peek(ev: *Eval, id: NodeId, depth: u32) ?Value {
    const c = ev.cur();
    const n = eval_ast.full(c, id);
    const v: Value = switch (n.kind) {
        .int => return value.int_value(eval_ast.int_of(n.v)),
        .string => return eval_ast.str_of(c, @intCast(n.v)),
        .local => eval.get_local(ev, eval_ast.var_of(c, @intCast(n.v))),
        .upvalue => blk: {
            const cells = ev.o.funcs.items(.upvals)[@backingInt(ev.cs.func)];
            if (n.v >= cells.len) return null;
            break :blk ev.o.cells.items[@backingInt(cells[@intCast(n.v)])];
        },
        .global => blk: {
            if (n.a != 0) return null;
            break :blk value.raw_get(&ev.o, ev.globals, eval_ast.name_value(c, n.name));
        },
        .paren => {
            if (depth >= DEPTH_MAX) return null;
            return peek(ev, n.a, depth + 1);
        },
        .unary => {
            // #t of a plain table or a string (t[#t])
            if (n.op != .len or depth >= DEPTH_MAX) return null;
            const t = peek(ev, n.a, depth + 1) orelse return null;
            if (t.kind == .string) return value.int_value(t.n);
            if (t.kind != .table or !plain_table(ev, t.u.t, false)) return null;
            return value.int_value(value.raw_len(&ev.o, t.u.t));
        },
        .index => blk: {
            if (depth >= DEPTH_MAX) return null;
            const t = peek(ev, n.a, depth + 1) orelse return null;
            const k = peek(ev, n.b, depth + 1) orelse return null;
            if (t.kind != .table or !plain_table(ev, t.u.t, true)) return null;
            break :blk value.raw_get(&ev.o, t.u.t, k);
        },
        else => return null,
    };
    if (v.kind == .pending) return null;
    return v;
}

/// The source-like text of a simple expression (r.items[1], grep(...)); "" when it is not
/// simple.
fn expr_text(arena: Allocator, c: *const Code, id: NodeId) Allocator.Error![]const u8 {
    var w: Out = .empty;
    if (!try write_expr(arena, &w, c, id, 0) or w.items.len > EXPR_MAX) return "";
    return w.items;
}

fn write_expr(
    arena: Allocator,
    w: *Out,
    c: *const Code,
    id: NodeId,
    depth: u32,
) Allocator.Error!bool {
    if (depth > DEPTH_MAX) return false;
    const n = eval_ast.full(c, id);
    switch (n.kind) {
        .local, .upvalue, .global => try w.appendSlice(arena, eval_ast.name_text(c, n.name)),
        .int => try w.print(arena, "{d}", .{eval_ast.int_of(n.v)}),
        .string => {
            const s = eval_ast.str_text(c, @intCast(n.v));
            if (s.len > STRING_MAX or std.mem.findAny(u8, s, "\"\\\n") != null) return false;
            try w.print(arena, "\"{s}\"", .{s});
        },
        .paren => {
            try w.append(arena, '(');
            if (!try write_expr(arena, w, c, n.a, depth + 1)) return false;
            try w.append(arena, ')');
        },
        .index => {
            if (!try write_expr(arena, w, c, n.a, depth + 1)) return false;
            const k = eval_ast.full(c, n.b);
            const key = if (k.kind == .string) eval_ast.str_text(c, @intCast(k.v)) else "";
            if (is_name(key)) {
                try w.print(arena, ".{s}", .{key});
            } else {
                try w.append(arena, '[');
                if (!try write_expr(arena, w, c, n.b, depth + 1)) return false;
                try w.append(arena, ']');
            }
        },
        .call => {
            if (!try write_expr(arena, w, c, n.a, depth + 1)) return false;
            try w.appendSlice(arena, "(...)");
        },
        .method_call => {
            if (!try write_expr(arena, w, c, n.a, depth + 1)) return false;
            try w.print(arena, ":{s}(...)", .{eval_ast.name_text(c, n.name)});
        },
        else => return false,
    }
    return true;
}

fn is_name(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |b| {
        if (!is_word(b)) return false;
    }
    return true;
}

fn value_desc(arena: Allocator, ev: *const Eval, v: Value) Allocator.Error![]const u8 {
    return switch (v.kind) {
        .nil => "nil",
        .bool => if (v.u.b) "true" else "false",
        .int => arena.print("the number {d}", .{v.u.i}),
        .float => blk: {
            var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            break :blk arena.print("the number {s}", .{value.fmt_float(&buf, v.u.f)});
        },
        .string => "a string",
        .function => "a function",
        .table => if (ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) "a text " ++
            "result" else "a table",
        else => value.type_name(v),
    };
}

/// "has fields path, text (+2 more)", "is a list of 3 entries", "is empty".
fn table_desc(arena: Allocator, ev: *const Eval, t: value.TableId) Allocator.Error![]const u8 {
    const i = @backingInt(t);
    const arr = ev.o.tables.items(.arr)[i].items;
    const keys = ev.o.tables.items(.keys)[i].items;
    const vals = ev.o.tables.items(.vals)[i].items;
    var entries: usize = 0;
    for (arr) |x| {
        if (x.kind != .nil) entries += 1;
    }
    var names: usize = 0;
    for (keys, vals) |k, v| {
        if (k.kind == .string and v.kind != .nil) names += 1;
    }
    if (entries == 0 and names == 0) return "is empty";
    var w: Out = .empty;
    if (entries > 0) try w.print(
        arena,
        "is a list of {d} entr{s}",
        .{ entries, if (entries == 1) "y" else "ies" },
    );
    if (names > 0) {
        try w.appendSlice(arena, if (entries > 0) " and has fields " else "has fields ");
        var shown: usize = 0;
        for (keys, vals) |k, v| {
            if (k.kind != .string or v.kind == .nil) continue;
            if (shown == FIELDS_MAX) {
                try w.print(arena, " (+{d} more)", .{names - shown});
                break;
            }
            if (shown > 0) try w.appendSlice(arena, ", ");
            try w.appendSlice(arena, value.as_str(&ev.o, k));
            shown += 1;
        }
    }
    return w.items;
}

/// The key of `t` nearest to `key` (a different case, or at most NEAR_EDITS edits); "" when none.
fn nearest_key(ev: *const Eval, t: value.TableId, key: []const u8) []const u8 {
    const i = @backingInt(t);
    var best: []const u8 = "";
    var best_d: usize = NEAR_EDITS + 1;
    for (ev.o.tables.items(.keys)[i].items, ev.o.tables.items(.vals)[i].items) |k, v| {
        if (k.kind != .string or v.kind == .nil) continue;
        const s = value.as_str(&ev.o, k);
        const d = name_distance(s, key);
        if (d < best_d) {
            best = s;
            best_d = d;
        }
    }
    return best;
}

/// If `id` is `t.key` where `t` is a table with a near key, returns `" (did you mean '<k>?')"`,
/// otherwise `""`. Used by soft-nil method diagnostics so typos stay visible without aborting.
pub fn nil_field_hint(ev: *Eval, id: NodeId) Allocator.Error![]const u8 {
    if (id == 0) return "";
    const c = ev.cur();
    var cur = id;
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) {
        const pn = eval_ast.full(c, cur);
        if (pn.kind != .paren or pn.a == 0) break;
        cur = pn.a;
    }
    const n = eval_ast.full(c, cur);
    if (n.kind != .index) return "";
    const t = peek(ev, n.a, 0) orelse return "";
    const k = peek(ev, n.b, 0) orelse return "";
    if (t.kind != .table or k.kind != .string) return "";
    const near = nearest_key(ev, t.u.t, value.as_str(&ev.o, k));
    if (near.len == 0) return "";
    return ev.arena.print(" (did you mean '{s}'?)", .{near});
}

fn nearest_global(ev: *const Eval, c: *const Code, name: []const u8) []const u8 {
    var best: []const u8 = "";
    var best_d: usize = NEAR_EDITS + 1;
    const g = @backingInt(ev.globals);
    for (ev.o.tables.items(.keys)[g].items, ev.o.tables.items(.vals)[g].items) |k, v| {
        if (k.kind != .string or v.kind == .nil) continue;
        const s = value.as_str(&ev.o, k);
        const d = name_distance(s, name);
        if (d < best_d) {
            best = s;
            best_d = d;
        }
    }
    for (c.tree.vars.items) |v| {
        if (v.name == 0) continue;
        const s = eval_ast.name_text(c, v.name);
        const d = name_distance(s, name);
        if (d < best_d) {
            best = s;
            best_d = d;
        }
    }
    return best;
}

fn name_distance(a: []const u8, b: []const u8) usize {
    const far = std.math.maxInt(usize);
    if (std.mem.eql(u8, a, b)) return far;
    if (std.ascii.eqlIgnoreCase(a, b)) return 0;
    if (a.len < NEAR_NAME_MIN or b.len < NEAR_NAME_MIN) return far;
    if (a.len > NAME_MAX or b.len > NAME_MAX) return far;
    if (@max(a.len, b.len) - @min(a.len, b.len) > NEAR_EDITS) return far;
    var prev: [NAME_MAX + 1]usize = undefined;
    var cur: [NAME_MAX + 1]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (1..a.len + 1) |i| {
        cur[0] = i;
        for (1..b.len + 1) |j| {
            const cost: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
            cur[j] = @min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len];
}

test "find_use: a whole expression, the place the operation follows first" {
    const testing = std.testing;
    try testing.expectEqual(@as(?usize, 5), find_use("text(t.x)", "t", ".[:"));
    try testing.expectEqual(@as(?usize, 0), find_use("t = t", "t", ""));
    try testing.expectEqual(@as(?usize, null), find_use("total", "t", ""));
    try testing.expectEqual(@as(?usize, 6), find_use("x = r r.a", "r", ".[:"));
}

test "name_distance: case, edits and short names" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 0), name_distance("Path", "path"));
    try testing.expectEqual(@as(usize, 1), name_distance("items", "item"));
    try testing.expectEqual(std.math.maxInt(usize), name_distance("ab", "ac"));
    try testing.expectEqual(std.math.maxInt(usize), name_distance("same", "same"));
}
