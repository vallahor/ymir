//! The Lua blocks of a net on the one evaluator of the server (docs/workers.md, "Guards and
//! blocks"): each call is a new run with only the pure libraries, at most `STEPS_MAX` steps,
//! and `tok`, `res` and `op` as locals. The returned value comes back as its canonical Lua
//! literal and, for a table, as its fields: the engine reads outputs and handler arguments
//! from the fields, never from a text.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const engine = @import("../lua/engine.zig");
const eval = @import("../lua/eval.zig");
const host = @import("../lua/host.zig");
const value = @import("../lua/value.zig");
const LUA_KEYWORDS = @import("markdown.zig").LUA_KEYWORDS;

/// The Lua steps of one block call.
pub const STEPS_MAX: u32 = 100_000;
/// The depth of a token table (docs/workers.md, "Tokens").
pub const DEPTH_MAX: u32 = 16;
/// The entries of one table that a literal takes.
const ENTRIES_MAX: u32 = 65536;
/// The live memory of one block call.
const MEMORY_BYTES_MAX: usize = 16 << 20;
/// The stop polls of `STEPS_MAX` steps: the evaluator polls the stop every `STOP_EVERY` steps.
const STOP_POLLS_MAX: u64 = STEPS_MAX / eval.STOP_EVERY;
pub const STEPS_TEXT = std.fmt.comptimePrint("the block used more than {d} steps", .{STEPS_MAX});

/// The globals a block sees; `math` loses `random` and `randomseed`.
const PURE_GLOBALS = [_][]const u8{
    "string",   "table", "math",   "utf8", "json",   "re",    "type",   "tostring",
    "tonumber", "pairs", "ipairs", "next", "select", "error", "assert", "pcall",
};

/// Why a returned value is not a token.
pub const NotToken = enum {
    nil,
    function,
    thread,
    not_finite,
    key,
    depth,
    large,

    pub fn text(reason: NotToken) []const u8 {
        return switch (reason) {
            .nil => "nil is not a token",
            .function => "a token cannot hold a function",
            .thread => "a token cannot hold a thread",
            .not_finite => "a token number must be finite",
            .key => "a token table key must be a string or an integer",
            .depth => std.fmt.comptimePrint("a token table is deeper than {d}", .{DEPTH_MAX}),
            .large => "a token table has too many entries",
        };
    }
};

/// One string key of a returned table, with its value.
pub const Field = struct {
    key: []const u8,
    /// The canonical literal of the value; "" when it is not a token.
    literal: []const u8,
    /// The value is a number.
    number: ?f64 = null,
    /// The value is a string.
    string: ?[]const u8 = null,
    /// The value is a list (keys 1..n, n may be 0): the literal of each item, in order.
    items: ?[]const []const u8 = null,
    /// The value is a list of strings (keys 1..n, n may be 0): each string in order.
    string_items: ?[]const []const u8 = null,
    /// The value is a table with a JSON form: its JSON text (a list is an array).
    json: ?[]const u8 = null,
};

pub const Returned = struct {
    /// The first returned value is exactly `true`.
    is_true: bool = false,
    /// The canonical literal of the first returned value; "" when it is not a token.
    literal: []const u8 = "",
    /// Why the first returned value is not a token; null: it is one.
    not_token: ?NotToken = null,
    /// The first returned value is a table.
    is_table: bool = false,
    /// Its string keys, sorted; a table with another key kind has `other_keys`.
    fields: []const Field = &.{},
    other_keys: bool = false,
};

pub const Outcome = union(enum) {
    returned: Returned,
    /// The block did not compile or raised an error: the evaluator's message.
    failed: []const u8,
    /// The block passed `STEPS_MAX` steps.
    steps,
};

pub const Call = struct {
    /// The block text, each line with its LF.
    block: []const u8,
    /// The chunk name in messages: the net file, `NAME.md`.
    name: []const u8,
    /// The md line of the block's fence: an error names the md line of the block line.
    /// 0: the lines of the block.
    fence_line: u32 = 0,
    /// Canonical literals; "nil": absent.
    tok: []const u8 = "nil",
    res: []const u8 = "nil",
    /// The operation id; "": nil.
    op: []const u8 = "",
};

const Run = struct {
    arena: Allocator,
    polls: u64 = 0,
    failure: []const u8 = "",
    returned: Returned = .{},
};

/// Runs one block. The texts of the outcome live in `arena`; `gpa` holds the run.
pub fn run(gpa: Allocator, arena: Allocator, call: Call) Allocator.Error!Outcome {
    assert(call.block.len > 0);
    assert(call.tok.len > 0 and call.res.len > 0);
    var source: Writer.Allocating = .init(arena);
    const w = &source.writer;
    // The prefix is one line, then `fence_line - 1` empty lines: the line N of the block is
    // the line `fence_line + N` of the chunk, its md line.
    w.print("local tok, res, op = {s}, {s}, ", .{ call.tok, call.res }) catch
        return error.OutOfMemory;
    if (call.op.len == 0) {
        w.writeAll("nil") catch return error.OutOfMemory;
    } else {
        write_string(w, call.op) catch return error.OutOfMemory;
    }
    w.writeAll(" return (function()\n") catch return error.OutOfMemory;
    if (call.fence_line > 1) {
        w.splatByteAll('\n', call.fence_line - 1) catch return error.OutOfMemory;
    }
    w.print("{s}end)()", .{call.block}) catch return error.OutOfMemory;
    var state: Run = .{ .arena = arena };
    const chunk = try arena.print("={s}", .{call.name});
    const end = engine.run(gpa, .{ .ctx = &state, .vtable = &HOST }, source.written(), .{
        .chunk = chunk,
        .mem_limit = MEMORY_BYTES_MAX,
        .setup = setup,
        .lib_ctx = &state,
        .on_return = take,
        .prelude_sites = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.LuaError, error.WriteFailed => return .{ .failed = "the block failed" },
    };
    return switch (end) {
        .done => .{ .returned = state.returned },
        .stopped => .steps,
        .failed, .exited => .{ .failed = state.failure },
    };
}

const HOST: host.Host.VTable = .{ .out = out, .stop = stop };

fn out(ctx: *anyopaque, kind: host.Kind, text: []const u8) Writer.Error!void {
    const state: *Run = @ptrCast(@alignCast(ctx));
    switch (kind) {
        .err => state.failure = state.arena.dupe(u8, text) catch return error.WriteFailed,
        .text, .console, .result => {},
    }
}

fn stop(ctx: *anyopaque) bool {
    const state: *Run = @ptrCast(@alignCast(ctx));
    state.polls += 1;
    return state.polls > STOP_POLLS_MAX;
}

/// Keeps only the pure globals: no output, no load, no clock, no random.
fn setup(ev: *eval.Eval) value.Error!void {
    const pure = try value.new_table(&ev.o, ev.arena, 0, .none);
    for (PURE_GLOBALS) |name| {
        const found = value.raw_get_str(&ev.o, ev.globals, name);
        if (found.kind == .nil) continue;
        try value.raw_set_str(&ev.o, ev.arena, pure, name, found);
    }
    const math = value.raw_get_str(&ev.o, pure, "math");
    if (math.kind == .table) {
        const copy = try value.new_table(&ev.o, ev.arena, 0, .none);
        var key = value.NIL;
        var entries: u32 = 0;
        while (entries < ENTRIES_MAX) : (entries += 1) {
            const next = value.table_next(&ev.o, math.u.t, key) orelse break;
            if (next.k.kind == .nil) break;
            key = next.k;
            if (next.k.kind == .string) {
                const name = value.as_str(&ev.o, next.k);
                const Hidden = enum { random, randomseed };
                if (std.meta.stringToEnum(Hidden, name) != null) continue;
            }
            try value.raw_set(&ev.o, ev.arena, copy, next.k, next.v);
        }
        try value.raw_set_str(&ev.o, ev.arena, pure, "math", value.table_value(copy));
    }
    try value.raw_set_str(&ev.o, ev.arena, pure, "_G", value.table_value(pure));
    ev.globals = pure;
}

fn take(ev: *eval.Eval, results: []const value.Value) value.Error!void {
    const state: *Run = @ptrCast(@alignCast(ev.lib_ctx.?));
    const first = if (results.len > 0) results[0] else value.NIL;
    state.returned = try returned_of(state.arena, &ev.o, first);
}

fn returned_of(
    arena: Allocator,
    objects: *const value.Objects,
    first: value.Value,
) Allocator.Error!Returned {
    var returned: Returned = .{
        .is_true = first.kind == .bool and first.u.b,
        .is_table = first.kind == .table,
    };
    switch (try literal(arena, objects, first)) {
        .literal => |text| returned.literal = text,
        .not_token => |reason| returned.not_token = reason,
    }
    if (first.kind != .table) return returned;
    var fields: std.ArrayList(Field) = .empty;
    var key = value.NIL;
    var entries: u32 = 0;
    while (entries < ENTRIES_MAX) : (entries += 1) {
        const next = value.table_next(objects, first.u.t, key) orelse break;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) {
            returned.other_keys = true;
            continue;
        }
        var field: Field = .{
            .key = try arena.dupe(u8, value.as_str(objects, next.k)),
            .literal = switch (try literal(arena, objects, next.v)) {
                .literal => |text| text,
                .not_token => "",
            },
        };
        switch (next.v.kind) {
            .int => field.number = @floatFromInt(next.v.u.i),
            .float => field.number = next.v.u.f,
            .string => field.string = try arena.dupe(u8, value.as_str(objects, next.v)),
            .table => {
                if (try list_of(arena, objects, next.v.u.t)) |list| {
                    field.items = list.items;
                    field.string_items = list.strings;
                }
                field.json = try json_of(arena, objects, next.v);
            },
            else => {},
        }
        try fields.append(arena, field);
    }
    std.mem.sort(Field, fields.items, {}, field_before);
    returned.fields = fields.items;
    return returned;
}

fn field_before(_: void, a: Field, b: Field) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

const ListItems = struct {
    items: []const []const u8,
    strings: ?[]const []const u8,
};

/// The literals (and raw strings when every item is a string) of a list (keys 1..n); null:
/// the table has another key.
fn list_of(
    arena: Allocator,
    objects: *const value.Objects,
    table: value.TableId,
) Allocator.Error!?ListItems {
    var entries: std.ArrayList(Entry) = .empty;
    var key = value.NIL;
    var count: u32 = 0;
    while (count < ENTRIES_MAX) : (count += 1) {
        const next = value.table_next(objects, table, key) orelse return null;
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .int) return null;
        try entries.append(arena, .{ .key = next.k, .item = next.v });
    } else return null;
    std.mem.sort(Entry, entries.items, objects, entry_before);
    if (!is_list(entries.items)) return null;
    const items = try arena.alloc([]const u8, entries.items.len);
    var all_strings = true;
    for (entries.items, items) |entry, *slot| {
        if (entry.item.kind != .string) all_strings = false;
        slot.* = switch (try literal(arena, objects, entry.item)) {
            .literal => |text| text,
            .not_token => "",
        };
    }
    var strings: ?[]const []const u8 = null;
    if (all_strings) {
        const raw_strings = try arena.alloc([]const u8, entries.items.len);
        for (entries.items, raw_strings) |entry, *slot| {
            slot.* = try arena.dupe(u8, value.as_str(objects, entry.item));
        }
        strings = raw_strings;
    }
    return .{ .items = items, .strings = strings };
}

pub const Literal = union(enum) {
    literal: []const u8,
    not_token: NotToken,
};

/// The canonical Lua literal of a token: sorted keys (integers, then strings), a list as
/// `{a, b}`, one form per value. Its length is the size of the token.
pub fn literal(
    arena: Allocator,
    objects: *const value.Objects,
    token: value.Value,
) Allocator.Error!Literal {
    var text: Writer.Allocating = .init(arena);
    const reason = write_literal(arena, &text.writer, objects, token, 0) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (reason) |why| return .{ .not_token = why };
    return .{ .literal = text.written() };
}

const Entry = struct { key: value.Value, item: value.Value };

/// The JSON text of a value: a list is an array, a table with string keys an object; null:
/// it has no JSON form (another key, a function, a number that is not finite, too deep).
fn json_of(
    arena: Allocator,
    objects: *const value.Objects,
    token: value.Value,
) Allocator.Error!?[]const u8 {
    var text: Writer.Allocating = .init(arena);
    const ok = write_json(arena, &text.writer, objects, token, 0) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (!ok) return null;
    return text.written();
}

fn write_json(
    arena: Allocator,
    w: *Writer,
    objects: *const value.Objects,
    token: value.Value,
    depth: u32,
) (Writer.Error || Allocator.Error)!bool {
    switch (token.kind) {
        .nil, .function, .pending, .thread => return false,
        .bool => try w.writeAll(if (token.u.b) "true" else "false"),
        .int => try w.print("{d}", .{token.u.i}),
        .float => {
            if (!std.math.isFinite(token.u.f)) return false;
            try std.json.Stringify.value(token.u.f, .{}, w);
        },
        .string => try std.json.Stringify.value(value.as_str(objects, token), .{}, w),
        .table => {
            if (depth >= DEPTH_MAX) return false;
            var entries: std.ArrayList(Entry) = .empty;
            var key = value.NIL;
            var count: u32 = 0;
            while (count < ENTRIES_MAX) : (count += 1) {
                const next = value.table_next(objects, token.u.t, key) orelse break;
                if (next.k.kind == .nil) break;
                key = next.k;
                switch (next.k.kind) {
                    .int, .string => {},
                    else => return false,
                }
                try entries.append(arena, .{ .key = next.k, .item = next.v });
            } else return false;
            std.mem.sort(Entry, entries.items, objects, entry_before);
            const list = is_list(entries.items);
            try w.writeByte(if (list) '[' else '{');
            for (entries.items, 0..) |entry, index| {
                if (index > 0) try w.writeByte(',');
                if (!list) {
                    if (entry.key.kind != .string) return false;
                    try std.json.Stringify.value(value.as_str(objects, entry.key), .{}, w);
                    try w.writeByte(':');
                }
                if (!try write_json(arena, w, objects, entry.item, depth + 1)) return false;
            }
            try w.writeByte(if (list) ']' else '}');
        },
    }
    return true;
}

fn write_literal(
    arena: Allocator,
    w: *Writer,
    objects: *const value.Objects,
    token: value.Value,
    depth: u32,
) (Writer.Error || Allocator.Error)!?NotToken {
    switch (token.kind) {
        .nil => return .nil,
        .function, .pending => return .function,
        .thread => return .thread,
        .bool => try w.writeAll(if (token.u.b) "true" else "false"),
        .int => try w.print("{d}", .{token.u.i}),
        .float => {
            const number = token.u.f;
            if (!std.math.isFinite(number)) return .not_finite;
            // An integral float keeps its ".0": the literal reads back as a float.
            if (@abs(number) >= 1e15) {
                try w.print("{e}", .{number});
            } else if (number == @trunc(number)) {
                try w.print("{d:.1}", .{number});
            } else {
                try w.print("{d}", .{number});
            }
        },
        .string => try write_string(w, value.as_str(objects, token)),
        .table => {
            if (depth >= DEPTH_MAX) return .depth;
            var entries: std.ArrayList(Entry) = .empty;
            var key = value.NIL;
            var count: u32 = 0;
            while (count < ENTRIES_MAX) : (count += 1) {
                const next = value.table_next(objects, token.u.t, key) orelse break;
                if (next.k.kind == .nil) break;
                key = next.k;
                switch (next.k.kind) {
                    .int, .string => {},
                    else => return .key,
                }
                try entries.append(arena, .{ .key = next.k, .item = next.v });
            } else return .large;
            std.mem.sort(Entry, entries.items, objects, entry_before);
            const list = is_list(entries.items);
            try w.writeByte('{');
            for (entries.items, 0..) |entry, index| {
                if (index > 0) try w.writeAll(", ");
                if (!list) try write_key(w, objects, entry.key);
                const inner = try write_literal(arena, w, objects, entry.item, depth + 1);
                if (inner) |why| return why;
            }
            try w.writeByte('}');
        },
    }
    return null;
}

fn entry_before(objects: *const value.Objects, a: Entry, b: Entry) bool {
    if (a.key.kind == .int and b.key.kind == .int) return a.key.u.i < b.key.u.i;
    if (a.key.kind == .int) return true;
    if (b.key.kind == .int) return false;
    const left = value.as_str(objects, a.key);
    const right = value.as_str(objects, b.key);
    return std.mem.order(u8, left, right) == .lt;
}

fn is_list(entries: []const Entry) bool {
    for (entries, 1..) |entry, position| {
        if (entry.key.kind != .int) return false;
        if (entry.key.u.i != @as(i64, @intCast(position))) return false;
    }
    return true;
}

fn write_key(w: *Writer, objects: *const value.Objects, key: value.Value) Writer.Error!void {
    if (key.kind == .int) return w.print("[{d}] = ", .{key.u.i});
    const name = value.as_str(objects, key);
    if (is_name(name)) return w.print("{s} = ", .{name});
    try w.writeByte('[');
    try write_string(w, name);
    try w.writeAll("] = ");
}

fn is_name(text: []const u8) bool {
    if (text.len == 0) return false;
    if (LUA_KEYWORDS.has(text)) return false;
    for (text, 0..) |byte, index| {
        const letter = std.ascii.isAlphabetic(byte) or byte == '_';
        if (index == 0 and !letter) return false;
        if (!letter and !std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// A Lua string literal in double quotes. Bytes of valid UTF-8 stay; a control byte, and any
/// byte over 127 in text that is not UTF-8, is `\ddd`.
pub fn write_string(w: *Writer, text: []const u8) Writer.Error!void {
    const utf8 = std.unicode.utf8ValidateSlice(text);
    try w.writeByte('"');
    for (text) |byte| {
        switch (byte) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 11, 12, 14...31, 127 => try w.print("\\{d:0>3}", .{byte}),
            128...255 => if (utf8) try w.writeByte(byte) else try w.print("\\{d:0>3}", .{byte}),
            else => try w.writeByte(byte),
        }
    }
    try w.writeByte('"');
}
