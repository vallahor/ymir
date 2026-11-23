//! The host seam and the output path. `Host` is the one interface between the evaluator and
//! what runs it: the evaluator reaches the outside only through it. Here also: out (the output
//! limit, a long text cut with a note), show (how print and a returned value display a value)
//! and the display copy of a table json.encode refuses (show_cut).
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const cm_json = @import("support/json.zig");
const json = @import("json.zig");
const meta = @import("meta.zig");

const Eval = eval.Eval;
const Value = value.Value;
const Error = value.Error;
const TableId = value.TableId;
const NIL = value.NIL;

/// The longest text one output carries; a longer one is cut with a note.
pub const VALUE_LIMIT: usize = 1 << 20;
/// The bytes all outputs of a run carry together.
pub const OUTPUT_LIMIT: usize = 4 * 1024 * 1024;
pub const MIB: usize = 1 << 20;

/// Output kinds: print's text, console.* lines, the chunk's returned value, the run's error.
pub const Kind = enum(u8) { text = 0, console = 1, result = 2, err = 3 };

/// A finished tool call as `Host.wait` gives it.
pub const CallResult = struct {
    /// The result's text (what tostring of the result gives).
    text: []const u8,
    /// The result's fields as one JSON object.
    details_json: []const u8,
    /// The tool failed (the text says why).
    failed: bool,
};

pub const CallError = error{ OutOfMemory, Refused, Stopped };

/// What the evaluator needs from the program that runs it. Every effect of a run goes through
/// these functions, so the embedder decides each one: the `script` entry writes output to the
/// standard streams and has no tools; codemode (P6) routes calls to the harness under the policy
/// check. The text slices passed in live only for the call: a host that keeps one copies it.
pub const Host = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// One output of `kind`, without a line end.
        out: *const fn (ctx: *anyopaque, kind: Kind, text: []const u8) std.Io.Writer.Error!void,
        /// True when the run must end now (cancel, steer, deadline). Polled at calls and loop
        /// back-edges every `eval.STOP_EVERY` steps and before each output.
        stop: *const fn (ctx: *anyopaque) bool,
        /// Starts tool `name` with its arguments as a JSON object: the call's id. Null: the
        /// host has no tools.
        call: ?*const fn (
            ctx: *anyopaque,
            name: []const u8,
            args_json: []const u8,
        ) CallError!u32 = null,
        /// Waits until each call of `ids` has ended; `results[i]` is the result of `ids[i]`,
        /// its text in `arena`.
        wait: ?*const fn (
            ctx: *anyopaque,
            ids: []const u32,
            arena: Allocator,
            results: []CallResult,
        ) CallError!void = null,
        /// The session store: the JSON text stored under `key` (in `arena`), or null.
        load: ?*const fn (
            ctx: *anyopaque,
            key: []const u8,
            arena: Allocator,
        ) Allocator.Error!?[]const u8 = null,
        /// Stores the JSON text under `key` for the session: "" when kept, else why not.
        store: ?*const fn (
            ctx: *anyopaque,
            key: []const u8,
            json_text: []const u8,
        ) Allocator.Error![]const u8 = null,
    };

    pub fn out(h: Host, kind: Kind, text: []const u8) std.Io.Writer.Error!void {
        return h.vtable.out(h.ctx, kind, text);
    }

    pub fn stop(h: Host) bool {
        return h.vtable.stop(h.ctx);
    }
};

/// A host over writers, with no tools and no stop: text and results go to `text`, console lines
/// to `console`, the error as "error: MSG" to `err`; each output ends with a line end.
pub const WriterHost = struct {
    text: *std.Io.Writer,
    console: *std.Io.Writer,
    err: *std.Io.Writer,
    /// Flushes `text` after each output, so a reader of a pipe gets each line when it is made.
    flush_text: bool = false,

    pub fn host(w: *WriterHost) Host {
        return .{ .ctx = w, .vtable = &.{ .out = writer_out, .stop = never_stop } };
    }

    fn writer_out(ctx: *anyopaque, kind: Kind, text: []const u8) std.Io.Writer.Error!void {
        const w: *WriterHost = @ptrCast(@alignCast(ctx));
        switch (kind) {
            .text, .result => {
                try w.text.print("{s}\n", .{text});
                if (w.flush_text) try w.text.flush();
            },
            .console => try w.console.print("{s}\n", .{text}),
            .err => try w.err.print("error: {s}\n", .{text}),
        }
    }

    fn never_stop(_: *anyopaque) bool {
        return false;
    }
};

/// One output of the run, cut and charged to the output limit.
pub fn out(ev: *Eval, kind: Kind, s: []const u8) Error!void {
    try eval.check_stop(ev, 0);
    return send_out(ev, kind, try cut_out(ev, s));
}

/// One output, charged to the output limit (its bytes and one for the line end).
fn send_out(ev: *Eval, kind: Kind, s: []const u8) Error!void {
    assert(ev.output <= OUTPUT_LIMIT);
    if (s.len + 1 > OUTPUT_LIMIT - ev.output) {
        @branchHint(.cold);
        return eval.throw(
            ev,
            try ev.arena.print(
                "output limit (4 MiB): {s} went out in {d} outputs before this one of {s}; " ++
                    "print counts, pick fields or a part (s:sub(i, j)), or write the rest to a " ++
                    "file",
                .{ try size_text(ev, ev.output), ev.outputs, try size_text(ev, s.len) },
            ),
        );
    }
    // The check above keeps output at most OUTPUT_LIMIT, so the sum fits u32.
    ev.output += @intCast(s.len + 1);
    ev.outputs += 1;
    try ev.host.out(kind, s);
}

/// A text over VALUE_LIMIT goes out cut, with a note naming its size.
fn cut_out(ev: *Eval, s: []const u8) Error![]const u8 {
    if (s.len <= VALUE_LIMIT) {
        @branchHint(.likely);
        return s;
    }
    const note = try ev.arena.print(
        "\n… (cut: {s} in all; print parts: {s})",
        .{ try size_text(ev, s.len), try parts_hint(ev, s.len) },
    );
    return std.mem.concat(ev.arena, u8, &.{ s[0..utf8_floor(s, VALUE_LIMIT - note.len)], note });
}

/// The largest length up to n that does not split a sequence.
fn utf8_floor(s: []const u8, n: usize) usize {
    var k = @min(n, s.len);
    while (k > 0 and k < s.len and (s[k] & 0xC0) == 0x80) k -= 1;
    return k;
}

/// n bytes as text: "N bytes" under 1 MiB, else "N.N MiB".
pub fn size_text(ev: *Eval, n: usize) Error![]const u8 {
    if (n < MIB) return ev.arena.print("{d} bytes", .{n});
    const f: f64 = @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(MIB));
    return ev.arena.print("{d:.1} MiB", .{f});
}

/// How to print a text of n bytes in parts of 1 MiB.
pub fn parts_hint(ev: *Eval, n: usize) Error![]const u8 {
    return ev.arena.print(
        "s:sub(1, {d}), s:sub({d}, {d}), ... ({d} parts)",
        .{ MIB, MIB + 1, 2 * MIB, (n + MIB - 1) / MIB },
    );
}

/// A string as it is, nil as "nil", a text-like table by its text, a table with __tostring or
/// __name as tostring gives it, an array of like objects as a TOON table, else its JSON
/// (show_cut when json.encode refuses a table). The text is in `buf`, a literal, the byte store
/// or `ev.json_buf`: use it before the next show.
pub fn show(ev: *Eval, v: Value, buf: *[value.NUMBER_TEXT_MAX]u8) Error![]const u8 {
    switch (v.kind) {
        .string => return value.as_str(&ev.o, v),
        .nil => return "nil",
        .bool => return if (v.u.b) "true" else "false",
        .int => return value.int_text(buf, v.u.i),
        .float => return cm_json.json_float_text(buf, v.u.f) orelse eval.throw(
            ev,
            "non-finite JSON number",
        ),
        .function => return eval.throw_at_caller(ev, "json.encode: function is not a JSON value"),
        .table => {
            if (ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) return value.as_str(
                &ev.o,
                try meta.tostring_value(ev, v),
            );
            if (meta.has_tostring(ev, v)) return value.as_str(&ev.o, try meta.tostring_meta(ev, v));
        },
        .thread, .pending => return json.encode(ev, &.{v}),
    }
    const s = json.encode(ev, &.{v}) catch |e| {
        if (e != error.LuaError or ev.unsupported) return e;
        return show_cut(ev, v);
    };
    if (ev.o.tables.items(.meta)[@backingInt(v.u.t)] != .object) {
        const first = value.raw_get(&ev.o, v.u.t, value.int_value(1));
        if (first.kind == .table and first.u.t != ev.json_null and
            ev.o.tables.items(.meta)[@backingInt(first.u.t)] != .text)
        {
            if (tabular(&ev.o, ev.json_null, v.u.t)) {
                if (try @import("toon.zig").show_table(ev, v.u.t)) |t| return t;
            }
        }
    }
    return s;
}

/// The deepest nesting the TOON shape check follows.
pub const TOON_DEPTH_MAX = 256;

const JsonKind = enum { primitive, array, object };

fn json_kind(o: *const value.Objects, null_table: TableId, v: Value) JsonKind {
    if (v.kind != .table or v.u.t == null_table) return .primitive;
    return if (json.is_object(o, v.u.t)) .object else .array;
}

fn entry_count(o: *const value.Objects, t: TableId) u32 {
    var it: json.Entries = .{};
    var n: u32 = 0;
    while (it.next(o, t)) |_| n += 1;
    return n;
}

/// Whether array t (one json.encode accepts) is a TOON tabular array: every item an object of
/// the first one's shape.
fn tabular(o: *const value.Objects, null_table: TableId, t: TableId) bool {
    const template = value.raw_get(o, t, value.int_value(1));
    var it: json.Entries = .{};
    while (it.next(o, t)) |e| {
        if (!same_shape(o, null_table, template, e.v, 0)) return false;
    }
    return true;
}

/// c has the keys of the non-empty object t, each column
/// primitive in both or a nested object of the same shape. Recursion is bounded by
/// TOON_DEPTH_MAX (and by json.DEPTH_MAX, as json.encode accepted the value).
fn same_shape(o: *const value.Objects, null_table: TableId, t: Value, c: Value, depth: u32) bool {
    if (depth > TOON_DEPTH_MAX) return false;
    if (json_kind(o, null_table, t) != .object or json_kind(
        o,
        null_table,
        c,
    ) != .object) return false;
    const n = entry_count(o, t.u.t);
    if (n == 0 or entry_count(o, c.u.t) != n) return false;
    var it: json.Entries = .{};
    while (it.next(o, t.u.t)) |e| {
        const cf = value.raw_get(o, c.u.t, e.k);
        if (cf.kind == .nil) return false;
        switch (json_kind(o, null_table, e.v)) {
            .array => return false,
            .object => if (!same_shape(o, null_table, e.v, cf, depth + 1)) return false,
            .primitive => if (json_kind(o, null_table, cf) != .primitive) return false,
        }
    }
    return true;
}

/// What the display copy keeps.
const Cut = struct {
    items: u32, // the items or keys kept of one table
    chars: u32, // the bytes kept of one string
    nodes: i32, // the values left to copy (the JSON node limit)
    ancestors: [json.DEPTH_MAX + 1]TableId = undefined,
};

/// Each try that still does not encode keeps half as much. At
/// most about 21 tries: items and chars halve down to 1.
fn show_cut(ev: *Eval, v: Value) Error![]const u8 {
    var c: Cut = .{ .items = json.OBJECT_KEYS_MAX - 1, .chars = VALUE_LIMIT, .nodes = 0 };
    var budget: i32 = 60000; // under the JSON node limit (65536), with room for the notes
    while (true) {
        ev.err = NIL;
        c.nodes = budget;
        const copy = try show_copy(ev, &c, v, 0);
        if (json.encode(ev, &.{copy})) |s| {
            return s;
        } else |e| {
            if (e != error.LuaError or ev.unsupported) return e;
            if (c.items == 1 and c.chars == 1) return e;
        }
        c.items = @max(c.items / 2, 1);
        c.chars = @max(c.chars / 2, 1);
        budget = @max(@divTrunc(budget, 2), 1);
    }
}

/// Arrays, objects and strings cut with a note naming the full
/// size, other keys as text, a function, a cycle or a table past the depth limit as a "<...>"
/// string. Recursion is bounded by json.DEPTH_MAX.
fn show_copy(ev: *Eval, c: *Cut, v: Value, depth: u32) Error!Value {
    c.nodes -= 1;
    switch (v.kind) {
        .string => {
            if (v.n <= c.chars) return v;
            const s = value.as_str(&ev.o, v);
            return eval.str_fmt(
                ev,
                "{s}… ({s} in all)",
                .{ s[0..utf8_floor(s, c.chars)], try size_text(ev, s.len) },
            );
        },
        .function, .pending => return eval.str_fmt(ev, "<{s}>", .{value.type_name(v)}),
        .table => {},
        else => return v,
    }
    const t = v.u.t;
    if (t == ev.json_null) return v;
    if (depth >= json.DEPTH_MAX) return value.str_copy(&ev.o, ev.arena, "<depth limit>");
    for (c.ancestors[0..depth]) |a| {
        if (a == t) return value.str_copy(&ev.o, ev.arena, "<cycle>");
    }
    c.ancestors[depth] = t;
    var count: u32 = 0;
    var ints: u32 = 0;
    var max: i64 = 0;
    var it: json.Entries = .{};
    while (it.next(&ev.o, t)) |e| {
        count += 1;
        if (e.k.kind == .int and e.k.u.i >= 1) {
            ints += 1;
            max = @max(max, e.k.u.i);
        }
    }
    const tag = ev.o.tables.items(.meta)[@backingInt(t)];
    if (ints == count and max == count and (tag == .array or (tag != .object and count > 0))) {
        return copy_array(ev, c, t, count, depth);
    }
    var kept: u32 = 0;
    const copy = try value.new_table(&ev.o, ev.arena, 0, .object);
    it = .{};
    while (it.next(&ev.o, t)) |e| {
        if (kept == c.items or c.nodes <= 0) break;
        kept += 1;
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const key = if (e.k.kind == .string) e.k else try value.str_copy(
            &ev.o,
            ev.arena,
            value.basic_tostring(&ev.o, &buf, e.k),
        );
        try value.raw_set(&ev.o, ev.arena, copy, key, try show_copy(ev, c, e.v, depth + 1));
    }
    if (kept < count) {
        const note = try eval.str_fmt(
            ev,
            "{d} more keys ({d} in all): pick fields",
            .{ count - kept, count },
        );
        try value.raw_set_str(&ev.o, ev.arena, copy, "…", note);
    }
    return value.table_value(copy);
}

fn copy_array(ev: *Eval, c: *Cut, t: TableId, count: u32, depth: u32) Error!Value {
    var kept: u32 = 0;
    const copy = try value.new_table(&ev.o, ev.arena, @min(count, c.items) + 1, .array);
    for (1..count + 1) |n| {
        if (kept == c.items or c.nodes <= 0) break;
        kept += 1;
        const item = value.raw_get(&ev.o, t, value.int_value(@intCast(n)));
        try value.raw_set(
            &ev.o,
            ev.arena,
            copy,
            value.int_value(@intCast(n)),
            try show_copy(ev, c, item, depth + 1),
        );
    }
    if (kept < count) {
        const note = try eval.str_fmt(
            ev,
            "… {d} more items ({d} in all): print a part or pick fields",
            .{ count - kept, count },
        );
        try value.raw_set(&ev.o, ev.arena, copy, value.int_value(@as(i64, kept) + 1), note);
    }
    return value.table_value(copy);
}
