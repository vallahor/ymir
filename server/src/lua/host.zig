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
/// __name as tostring gives it, a list of text-like tables or a named map with one or more text
/// or multiline string values as sections (show_sections), else TOON (`toon.show_value`) with
/// JSON fallback (empty objects, or `show_cut` when json.encode refuses a table). The text is in
/// `buf`, a literal, the byte store, the run arena or `ev.json_buf`: use it before the next show.
pub fn show(ev: *Eval, v: Value, buf: *[value.NUMBER_TEXT_MAX]u8) Error![]const u8 {
    try eval.force_value_lazy(ev, v);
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
            if (try show_sections(ev, v.u.t)) |sections| return sections;
        },
        .thread, .pending => return json.encode(ev, &.{v}),
    }
    return show_encoded(ev, v);
}

/// A table with no text of its own: TOON (`toon.show_value`), else its JSON (`show_cut` when
/// json.encode refuses it, or empty `{}`). The text is in the run arena or `ev.json_buf`.
fn show_encoded(ev: *Eval, v: Value) Error![]const u8 {
    assert(v.kind == .table);
    const s = json.encode(ev, &.{v}) catch |e| {
        if (e != error.LuaError or ev.unsupported) return e;
        return show_cut(ev, v);
    };
    if (try show_collapsed_map(ev, v.u.t)) |collapsed| return collapsed;
    if (try @import("toon.zig").show_value(ev, v)) |t| return t;
    return s;
}

/// The most texts one sectioned display joins; a longer table shows as JSON.
pub const SECTIONS_MAX: usize = 64;

const Section = struct {
    key: []const u8,
    v: Value,

    fn before(_: void, a: Section, b: Section) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};

/// The display of a plain table that holds text-like tables (tool results) or multiline strings,
/// or null when `t` is not such a table. A list (keys 1..n) of text-like tables and strings gives
/// the texts with an empty line between them. A map with string keys and at least one text-like
/// table or multiline string gives a `=== key ===` section per key, the keys in byte order: a
/// text-like table by its text, a scalar as print shows it, and a plain table as TOON (with no
/// nested sections), so `{a = read{...}.text, rows = {...}, total = 2}` needs no JSON escapes
/// (docs/architecture/model-text.md: text and TOON, not escaped JSON, for a model).
fn show_sections(ev: *Eval, t: TableId) Error!?[]const u8 {
    if (ev.o.tables.items(.meta)[@backingInt(t)] != .none) return null;
    var sections: [SECTIONS_MAX]Section = undefined;
    var count: usize = 0;
    var texts: usize = 0;
    var multiline: usize = 0;
    var named: usize = 0;
    // The values a list does not take: scalars that are not strings, and plain tables.
    var map_only: usize = 0;
    var entries: json.Entries = .{};
    while (entries.next(&ev.o, t)) |entry| {
        if (count == SECTIONS_MAX) return null;
        switch (entry.v.kind) {
            .table => {
                if (ev.o.tables.items(.meta)[@backingInt(entry.v.u.t)] == .text) {
                    texts += 1;
                } else {
                    map_only += 1;
                }
            },
            .string => {
                if (std.mem.findScalar(u8, value.as_str(&ev.o, entry.v), '\n') != null) {
                    multiline += 1;
                }
            },
            .bool, .int, .float => map_only += 1,
            .nil, .function, .thread, .pending => return null,
        }
        switch (entry.k.kind) {
            .string => {
                sections[count] = .{ .key = value.as_str(&ev.o, entry.k), .v = entry.v };
                named += 1;
            },
            .int => {
                // Keys 1..n, each one time: the item goes to its place in the list.
                if (entry.k.u.i < 1 or entry.k.u.i > SECTIONS_MAX) return null;
                sections[count] = .{ .key = "", .v = entry.v };
            },
            else => return null,
        }
        count += 1;
    }
    const list = named == 0;
    if (!list and named != count) return null;
    if (list) {
        if (texts == 0 or map_only > 0) return null;
        for (0..count) |index| {
            const item = value.raw_get(&ev.o, t, value.int_value(@intCast(index + 1)));
            if (item.kind == .nil) return null;
            sections[index].v = item;
        }
    } else {
        if (texts == 0 and multiline == 0) return null;
        std.mem.sort(Section, sections[0..count], {}, Section.before);
    }
    assert(count > 0);

    var rendered: [SECTIONS_MAX][]const u8 = undefined;
    var number: [value.NUMBER_TEXT_MAX]u8 = undefined;
    for (sections[0..count], 0..) |section, index| {
        const text = switch (section.v.kind) {
            .bool => if (section.v.u.b) "true" else "false",
            .int => value.int_text(&number, section.v.u.i),
            .float => cm_json.json_float_text(&number, section.v.u.f) orelse return null,
            .table => try show_section_table(ev, section.v),
            else => value.as_str(&ev.o, try meta.tostring_value(ev, section.v)),
        };
        rendered[index] = if (section.v.kind == .int or section.v.kind == .float)
            try ev.arena.dupe(u8, text)
        else
            text;
    }

    var emitted: [SECTIONS_MAX]bool = @splat(false);
    var joined: std.ArrayList(u8) = .empty;
    var wrote_any = false;
    for (sections[0..count], 0..) |section, index| {
        if (emitted[index]) continue;
        emitted[index] = true;
        if (wrote_any) try joined.appendSlice(ev.arena, "\n\n");
        wrote_any = true;
        const body = rendered[index];
        if (!list) {
            try joined.appendSlice(ev.arena, "=== ");
            try joined.appendSlice(ev.arena, section.key);
            var dup_count: usize = 0;
            if (is_collapsible_section(body)) {
                for (index + 1..count) |j| {
                    if (emitted[j]) continue;
                    if (std.mem.eql(u8, rendered[j], body)) {
                        emitted[j] = true;
                        dup_count += 1;
                        try joined.appendSlice(ev.arena, ", ");
                        try joined.appendSlice(ev.arena, sections[j].key);
                    }
                }
            }
            if (dup_count > 0) try joined.appendSlice(ev.arena, " (identical)");
            try joined.appendSlice(ev.arena, " ===\n");
        }
        try joined.appendSlice(ev.arena, body);
    }
    return joined.items;
}

/// Multi-line bodies of meaningful size collapse when two keys in the same turn map are identical.
fn is_collapsible_section(text: []const u8) bool {
    return text.len >= 40 and std.mem.findScalar(u8, text, '\n') != null;
}

/// Collapses a plain named map (`show_encoded`) only when 2+ keys render to the exact same
/// multi-line table body, emitting `=== k1, k2 (identical) ===` once instead of duplicating rows.
/// Returns null when there are no collapsible duplicates so normal TOON output stays unchanged.
fn show_collapsed_map(ev: *Eval, t: TableId) Error!?[]const u8 {
    if (ev.o.tables.items(.meta)[@backingInt(t)] != .none) return null;
    var sections: [SECTIONS_MAX]Section = undefined;
    var count: usize = 0;
    var entries: json.Entries = .{};
    while (entries.next(&ev.o, t)) |entry| {
        if (count == SECTIONS_MAX) return null;
        if (entry.k.kind != .string) return null;
        if (entry.v.kind == .nil or entry.v.kind == .function or
            entry.v.kind == .thread or entry.v.kind == .pending) return null;
        sections[count] = .{ .key = value.as_str(&ev.o, entry.k), .v = entry.v };
        count += 1;
    }
    if (count < 2) return null;
    std.mem.sort(Section, sections[0..count], {}, Section.before);

    var rendered: [SECTIONS_MAX][]const u8 = undefined;
    var number: [value.NUMBER_TEXT_MAX]u8 = undefined;
    for (sections[0..count], 0..) |section, index| {
        const text = switch (section.v.kind) {
            .bool => if (section.v.u.b) "true" else "false",
            .int => try ev.arena.dupe(u8, value.int_text(&number, section.v.u.i)),
            .float => try ev.arena.dupe(u8, cm_json.json_float_text(&number, section.v.u.f) orelse return null),
            .table => blk: {
                const s = try json.encode(ev, &.{section.v});
                break :blk (try @import("toon.zig").show_value(ev, section.v)) orelse try ev.arena.dupe(u8, s);
            },
            else => value.as_str(&ev.o, try meta.tostring_value(ev, section.v)),
        };
        rendered[index] = text;
    }

    var has_dup = false;
    for (0..count) |i| {
        if (!is_collapsible_section(rendered[i])) continue;
        for (i + 1..count) |j| {
            if (std.mem.eql(u8, rendered[j], rendered[i])) {
                has_dup = true;
                break;
            }
        }
        if (has_dup) break;
    }
    if (!has_dup) return null;

    var emitted: [SECTIONS_MAX]bool = @splat(false);
    var joined: std.ArrayList(u8) = .empty;
    var wrote_any = false;
    for (sections[0..count], 0..) |section, index| {
        if (emitted[index]) continue;
        emitted[index] = true;
        if (wrote_any) try joined.appendSlice(ev.arena, "\n\n");
        wrote_any = true;
        const body = rendered[index];
        try joined.appendSlice(ev.arena, "=== ");
        try joined.appendSlice(ev.arena, section.key);
        var dup_count: usize = 0;
        if (is_collapsible_section(body)) {
            for (index + 1..count) |j| {
                if (emitted[j]) continue;
                if (std.mem.eql(u8, rendered[j], body)) {
                    emitted[j] = true;
                    dup_count += 1;
                    try joined.appendSlice(ev.arena, ", ");
                    try joined.appendSlice(ev.arena, sections[j].key);
                }
            }
        }
        if (dup_count > 0) try joined.appendSlice(ev.arena, " (identical)");
        try joined.appendSlice(ev.arena, " ===\n");
        try joined.appendSlice(ev.arena, body);
    }
    return joined.items;
}

/// The text of a table that is the value of one section: a text-like table by its text, any
/// other table by its __tostring or __name, else as a TOON table or its JSON. It does not make
/// sections of the table, so the display does not nest.
fn show_section_table(ev: *Eval, v: Value) Error![]const u8 {
    assert(v.kind == .table);
    if (ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) return value.as_str(
        &ev.o,
        try meta.tostring_value(ev, v),
    );
    if (meta.has_tostring(ev, v)) return value.as_str(&ev.o, try meta.tostring_meta(ev, v));
    const s = json.encode(ev, &.{v}) catch |e| {
        if (e != error.LuaError or ev.unsupported) return e;
        return show_cut(ev, v);
    };
    if (try @import("toon.zig").show_value(ev, v)) |t| return t;
    return s;
}

/// The deepest nesting the TOON shape check follows.
pub const TOON_DEPTH_MAX = 256;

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
            if (try @import("toon.zig").show_value(ev, copy)) |t| return t;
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
        .float => {
            if (!std.math.isFinite(v.u.f)) return value.table_value(ev.json_null);
            if (v.u.f == 0) return value.float_value(0.0);
            return v;
        },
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

/// A table tagged as a tool result with `text` as its text.
fn test_text_result(ev: *Eval, text: []const u8) !Value {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, t, "text", try value.str_copy(&ev.o, ev.arena, text));
    ev.o.tables.items(.meta)[@backingInt(t)] = .text;
    return value.table_value(t);
}

const TestPair = struct { []const u8, Value };

/// A plain table with the pairs of `pairs`, set in their order.
fn test_object(ev: *Eval, pairs: []const TestPair) !Value {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    for (pairs) |pair| try value.raw_set_str(&ev.o, ev.arena, t, pair[0], pair[1]);
    return value.table_value(t);
}

/// A plain table with `items` at the keys 1..n.
fn test_list(ev: *Eval, items: []const Value) !Value {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    for (items, 1..) |item, index| {
        try value.raw_set(&ev.o, ev.arena, t, value.int_value(@intCast(index)), item);
    }
    return value.table_value(t);
}

test "show: a map of a tool result, a list of rows, an object and scalars shows sections" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    var writers: WriterHost = .{ .text = w, .console = w, .err = w };
    var ev: Eval = undefined;
    try ev.init(arena_state.allocator(), writers.host());
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const rows = try test_list(&ev, &.{
        try test_object(&ev, &.{.{ "a", value.int_value(1) }}),
        try test_object(&ev, &.{.{ "a", value.int_value(2) }}),
    });
    const info = try test_object(&ev, &.{
        .{ "name", try value.str_copy(&ev.o, ev.arena, "a") },
        .{ "tags", try test_list(&ev, &.{
            try value.str_copy(&ev.o, ev.arena, "x"),
            try value.str_copy(&ev.o, ev.arena, "y"),
        }) },
    });
    const hits = try test_text_result(&ev, "a.zig\n1\tconst a = \"x\";");
    const map = try test_object(&ev, &.{
        .{ "rows", rows },
        .{ "hits", hits },
        .{ "total", value.int_value(2) },
        .{ "info", info },
        .{ "note", try value.str_copy(&ev.o, ev.arena, "two \"hits\"") },
        .{ "ratio", value.float_value(0.5) },
        .{ "ok", value.bool_value(true) },
    });
    try std.testing.expectEqualStrings(
        "=== hits ===\na.zig\n1\tconst a = \"x\";\n\n" ++
            "=== info ===\nname: a\ntags[2]: x,y\n\n" ++
            "=== note ===\ntwo \"hits\"\n\n" ++
            "=== ok ===\ntrue\n\n" ++
            "=== ratio ===\n0.5\n\n" ++
            "=== rows ===\n[2]{a}:\n  1\n  2\n\n" ++
            "=== total ===\n2",
        try show(&ev, map, &buf),
    );

    // With no tool result or multiline string, the same values render as TOON.
    const plain = try test_object(&ev, &.{ .{ "info", info }, .{ "total", value.int_value(2) } });
    try std.testing.expectEqualStrings(
        "info:\n  name: a\n  tags[2]: x,y\ntotal: 2",
        try show(&ev, plain, &buf),
    );

    // A map holding a multiline string renders raw sections with no JSON escapes.
    const raw_map = try test_object(&ev, &.{
        .{ "log", try value.str_copy(&ev.o, ev.arena, "line 1\n\"line 2\"") },
        .{ "total", value.int_value(2) },
    });
    try std.testing.expectEqualStrings(
        "=== log ===\nline 1\n\"line 2\"\n\n=== total ===\n2",
        try show(&ev, raw_map, &buf),
    );

    // A list takes text-like tables and strings only: with a list of rows it falls through to TOON.
    const list = try test_list(&ev, &.{ hits, rows });
    const listed = try show(&ev, list, &buf);
    try std.testing.expect(std.mem.startsWith(u8, listed, "[2]:\n  - "));
}

test "show: a section does not make sections of a map inside it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    var writers: WriterHost = .{ .text = w, .console = w, .err = w };
    var ev: Eval = undefined;
    try ev.init(arena_state.allocator(), writers.host());
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const inner = try test_object(&ev, &.{
        .{ "n", value.int_value(1) },
        .{ "r", try test_text_result(&ev, "inner") },
    });
    const map = try test_object(&ev, &.{
        .{ "inner", inner },
        .{ "outer", try test_text_result(&ev, "outer text") },
    });
    const shown = try show(&ev, map, &buf);
    try std.testing.expect(std.mem.startsWith(u8, shown, "=== inner ===\nn: 1\nr:"));
    try std.testing.expect(std.mem.endsWith(u8, shown, "\n\n=== outer ===\nouter text"));
    try std.testing.expect(std.mem.find(u8, shown, "=== r ===") == null);
}
test "show: collapses identical multiline sections and duplicate multiline tables in a return map" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    var writers: WriterHost = .{ .text = w, .console = w, .err = w };
    var ev: Eval = undefined;
    try ev.init(arena_state.allocator(), writers.host());
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const dup_text = "=== summary ===\nrow 1: titan.elements.div = 746\nrow 2: titan.elements.open = 525";
    const sec_map = try test_object(&ev, &.{
        .{ "a_res", try test_text_result(&ev, dup_text) },
        .{ "b_res", try test_text_result(&ev, dup_text) },
        .{ "count", value.int_value(2) },
    });
    const sec_out = try show(&ev, sec_map, &buf);
    try std.testing.expect(std.mem.find(u8, sec_out, "=== a_res, b_res (identical) ===\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, sec_out, "titan.elements.div = 746"));

    const row1 = try test_object(&ev, &.{
        .{ "callee", try value.str_copy(&ev.o, ev.arena, "titan.elements.div") },
        .{ "calls", value.int_value(746) },
    });
    const row2 = try test_object(&ev, &.{
        .{ "callee", try value.str_copy(&ev.o, ev.arena, "titan.elements.open") },
        .{ "calls", value.int_value(525) },
    });
    const tbl1 = try test_list(&ev, &.{ row1, row2 });
    const tbl2 = try test_list(&ev, &.{ row1, row2 });
    const plain_dup = try test_object(&ev, &.{
        .{ "titan_ext", tbl1 },
        .{ "titan_resolved", tbl2 },
        .{ "total", value.int_value(2) },
    });
    const plain_out = try show(&ev, plain_dup, &buf);
    try std.testing.expect(std.mem.find(u8, plain_out, "=== titan_ext, titan_resolved (identical) ===\n") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain_out, "titan.elements.div"));
}
