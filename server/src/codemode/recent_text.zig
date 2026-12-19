//! The plain text results whose data fields a script may read: `r = read{...}`, then
//! `r.lines`, `r.items` or `r.exit`. The run keeps the call of each recent plain result of read,
//! grep, bash, find and ls, by its text. A data field of that text is read from the text (bash,
//! find, ls) or from the call made again as data (codemode.zig string_field).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const model_text = @import("../harness/model_text.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

/// The tools whose plain results the run keeps.
pub const Tool = enum { read, grep, bash, find, ls };

/// A kept call: the tool, its index in the run's tool list and its arguments.
pub const Call = struct { tool: Tool, index: u32, args_json: []const u8 };

/// The results kept; one more clears the list first.
pub const RECENT_MAX = 32;

/// The last lines `tail` of a bash text gives.
const TAIL_LINES = 30;

/// The fields of tool data a script reads of a text.
pub const Field = enum {
    first,
    last,
    items,
    total,
    shown,
    truncated,
    next,
    exit,
    ok,
    tail,
    out,
    stdout,
    stderr,
    rows,
    count,
    matches,
    results,
    files,
    output,
    content,
    hits,
};

/// The kept calls by the hash of their text.
pub const Recent = struct {
    calls: std.AutoHashMapUnmanaged(u64, Call) = .empty,

    pub fn remember(recent: *Recent, arena: Allocator, text: []const u8, call: Call) Error!void {
        if (recent.calls.count() >= RECENT_MAX) recent.calls.clearRetainingCapacity();
        try recent.calls.put(arena, key_of(text), call);
        assert(recent.calls.count() <= RECENT_MAX);
    }

    pub fn get(recent: *const Recent, text: []const u8) ?Call {
        return recent.calls.get(key_of(text));
    }
};

fn key_of(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

const NO_FIELD_HOW = "': value is a string (not a tool result table). Core tools return " ++
    "tables directly (read: .lines/.content/.items; grep/files/symbols/db: .rows; " ++
    "run: .ok/.exit/.text/.tail). For try(expr) that may return a string/number " ++
    "(e.g. json.decode, write), use or_else(try(expr), fb) or type(r) == \"table\" and r.ok == false";

/// The error for a data field of a text that has no such field.
pub fn no_field(ev: *Eval, key: []const u8) Error {
    return eval.throw_at_caller(
        ev,
        try std.mem.concat(ev.arena, u8, &.{ "text has no field '", key, NO_FIELD_HOW }),
    );
}

/// A field of a bash text: the run ended with exit 0, and the text is its output; null: the
/// text does not give the field.
pub fn bash_field(ev: *Eval, s: Value, field: Field) Error!?Value {
    assert(s.kind == .string);
    switch (field) {
        .exit => return value.int_value(0),
        .ok => return value.bool_value(true),
        .out, .stdout, .output => return s,
        .tail => {},
        else => return null,
    }
    var last: [TAIL_LINES][]const u8 = undefined;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, value.as_str(&ev.o, s), '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        last[count % TAIL_LINES] = std.mem.trimEnd(u8, line, "\r");
        count += 1;
    }
    const kept = @min(count, TAIL_LINES);
    var out: std.ArrayList(u8) = .empty;
    for (count - kept..count) |i| {
        if (i > count - kept) try out.append(ev.arena, '\n');
        try out.appendSlice(ev.arena, last[i % TAIL_LINES]);
    }
    return try value.str_copy(&ev.o, ev.arena, out.items);
}

/// A field of a find or ls text, read from its lines: the paths, how many it shows, the total
/// (nil when the text is cut and does not say it) and whether it is cut; null: the text does
/// not give the field.
pub fn list_field(ev: *Eval, s: Value, field: Field) Error!?Value {
    assert(s.kind == .string);
    switch (field) {
        .total, .count, .shown, .truncated => {},
        .items, .files, .results, .matches, .output, .content => {},
        else => return null,
    }
    const text = try ev.arena.dupe(u8, value.as_str(&ev.o, s));
    var paths: std.ArrayList([]const u8) = .empty;
    var total: ?u64 = null;
    var truncated = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        if (raw_line.len == 0 and lines.index == null) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (output_cut(line)) {
            truncated = true;
        } else if (try model_text.list_line(ev.arena, line, &paths)) |n| {
            total = n;
            truncated = true;
        }
    }
    if (total == null and !truncated) total = paths.items.len;
    switch (field) {
        .total, .count => return if (total) |n| value.int_value(@intCast(n)) else NIL,
        .shown => return value.int_value(@intCast(paths.items.len)),
        .truncated => return value.bool_value(truncated),
        else => {},
    }
    const list = try value.new_table(&ev.o, ev.arena, 0, .array);
    for (paths.items, 1..) |path, i| try value.raw_set(
        &ev.o,
        ev.arena,
        list,
        value.int_value(@intCast(i)),
        try value.str_copy(&ev.o, ev.arena, path),
    );
    return value.table_value(list);
}

/// A line that says the text was cut here.
fn output_cut(line: []const u8) bool {
    const cut = "[ymir: output cut here; this text is incomplete: ";
    if (std.mem.startsWith(u8, line, cut) and std.mem.endsWith(u8, line, "]") and
        line.len > cut.len + 1) return true;
    return std.mem.startsWith(u8, line, "[\u{2026} ") and
        std.mem.find(u8, line, " bytes cut (lines ") != null and
        std.mem.endsWith(u8, line, "]");
}

/// The lines of a structured read as a list (ipairs, #, [i]) that s:lines() still calls as an
/// iterator.
pub fn lines_list(ev: *Eval, lines: TableId) Error!Value {
    const t = try value.new_table(&ev.o, ev.arena, 0, .array);
    const items = ev.o.tables.items(.arr)[@backingInt(lines)].items;
    for (0..items.len) |i| {
        const line = ev.o.tables.items(.arr)[@backingInt(lines)].items[i];
        if (line.kind == .nil) break;
        try value.raw_set(&ev.o, ev.arena, t, value.int_value(@intCast(i + 1)), line);
    }
    const mt = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        mt,
        "__metatable",
        try value.str_copy(&ev.o, ev.arena, "json.array"),
    );
    try value.raw_set_str(&ev.o, ev.arena, mt, "__call", try lib.builtin(ev, "lines", lines_call));
    ev.o.tables.items(.mt)[@backingInt(t)] = mt;
    return value.table_value(t);
}

/// list(s) and s:lines() on a read's lines list: string.lines of the arguments after the list.
fn lines_call(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const lines = value.raw_get_str(&ev.o, ev.string_lib, "lines");
    return eval.call_value(ev, lines, if (args.len > 0) args[1..] else args);
}
