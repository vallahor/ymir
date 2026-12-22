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
    {
        const shows = ev.lazy_shows;
        ev.lazy_shows = true;
        defer ev.lazy_shows = shows;
        try eval.force_value_lazy(ev, v);
    }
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

    if (list) {
        var joined: std.ArrayList(u8) = .empty;
        for (rendered[0..count], 0..) |body, index| {
            if (index > 0) try joined.appendSlice(ev.arena, "\n\n");
            try joined.appendSlice(ev.arena, body);
        }
        return joined.items;
    }
    var changed = false;
    return try emit_named_sections(ev.arena, sections[0..count], rendered[0..count], &changed);
}

/// Multi-line bodies of meaningful size collapse when two keys in the same turn map are identical.
fn is_collapsible_section(text: []const u8) bool {
    return text.len >= 40 and std.mem.findScalar(u8, text, '\n') != null;
}

const MERGE_GROUP_MAX: usize = 4;
const MERGE_ROWS_MAX: usize = 512;
const MERGE_OVERLAP_MIN_ROWS: usize = 2;

const ToonTable = struct {
    delim: u8,
    cols: []const u8,
    rows: []const []const u8,
};

const MergedRow = struct {
    mask: u4,
    row: []const u8,
};

/// Collapses a plain named map (`show_encoded`) when 2+ keys render to identical multi-line bodies
/// or share enough identical rows under the same TOON schema to merge with a leading `in` column.
/// Returns null when nothing collapses or merges so normal TOON output stays unchanged.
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

    var changed = false;
    const merged = try emit_named_sections(ev.arena, sections[0..count], rendered[0..count], &changed);
    return if (changed) merged else null;
}

/// Emits `=== key ===` sections, collapsing identical multi-line bodies and merging overlapping
/// same-schema TOON tables into one unified table with a leading `in` column.
fn emit_named_sections(
    arena: Allocator,
    sections: []const Section,
    rendered: []const []const u8,
    changed: *bool,
) Allocator.Error![]const u8 {
    assert(sections.len == rendered.len);
    assert(sections.len <= SECTIONS_MAX);
    var parsed: [SECTIONS_MAX]?ToonTable = @splat(null);
    for (rendered, 0..) |body, i| {
        parsed[i] = try parse_toon_table(arena, body);
    }

    var emitted: [SECTIONS_MAX]bool = @splat(false);
    var joined: std.ArrayList(u8) = .empty;
    var wrote_any = false;
    for (sections, 0..) |section, index| {
        if (emitted[index]) continue;
        emitted[index] = true;
        if (wrote_any) try joined.appendSlice(arena, "\n\n");
        wrote_any = true;
        const body = rendered[index];

        var dup_indices: [SECTIONS_MAX]usize = undefined;
        var dup_count: usize = 0;
        if (is_collapsible_section(body)) {
            for (index + 1..sections.len) |j| {
                if (emitted[j]) continue;
                if (std.mem.eql(u8, rendered[j], body)) {
                    emitted[j] = true;
                    dup_indices[dup_count] = j;
                    dup_count += 1;
                }
            }
        }
        if (dup_count > 0) {
            changed.* = true;
            try joined.appendSlice(arena, "=== ");
            try joined.appendSlice(arena, section.key);
            for (dup_indices[0..dup_count]) |j| {
                try joined.appendSlice(arena, ", ");
                try joined.appendSlice(arena, sections[j].key);
            }
            try joined.appendSlice(arena, " (identical) ===\n");
            try joined.appendSlice(arena, body);
            continue;
        }

        if (try try_merge_toon_group(
            arena,
            sections,
            rendered,
            parsed[0..sections.len],
            &emitted,
            index,
        )) |merged_section| {
            changed.* = true;
            try joined.appendSlice(arena, merged_section);
            continue;
        }

        try joined.appendSlice(arena, "=== ");
        try joined.appendSlice(arena, section.key);
        try joined.appendSlice(arena, " ===\n");
        try joined.appendSlice(arena, body);
    }
    return joined.items;
}

/// Parses a standalone TOON tabular array (`[N]{cols}:\n  row1\n  ...`) with unique rows.
/// Returns null for non-tabular text, tables with duplicate rows, or tables past `MERGE_ROWS_MAX`.
fn parse_toon_table(arena: Allocator, text: []const u8) Allocator.Error!?ToonTable {
    const nl = std.mem.findScalar(u8, text, '\n') orelse return null;
    const header = text[0..nl];
    if (header.len < 6 or header[0] != '[' or !std.mem.endsWith(u8, header, "}:")) return null;
    const mid = std.mem.find(u8, header, "]{") orelse return null;
    if (mid <= 1) return null;

    var count_part = header[1..mid];
    var delim: u8 = ',';
    const last_b = count_part[count_part.len - 1];
    if (last_b == '\t' or last_b == '|') {
        delim = last_b;
        count_part = count_part[0 .. count_part.len - 1];
    }
    const row_count = std.fmt.parseInt(usize, count_part, 10) catch return null;
    if (row_count < MERGE_OVERLAP_MIN_ROWS or row_count > MERGE_ROWS_MAX) return null;

    const cols = header[mid + 2 .. header.len - 2];
    if (cols.len == 0 or std.mem.findAny(u8, cols, "{}\r\n") != null) return null;

    var rows: std.ArrayList([]const u8) = .empty;
    try rows.ensureTotalCapacity(arena, row_count);
    var seen: std.hash_map.String(void) = .empty;
    var rest = text[nl + 1 ..];
    while (true) {
        const next_nl = std.mem.findScalar(u8, rest, '\n');
        const line = if (next_nl) |pos| rest[0..pos] else rest;
        if (line.len < 3 or line[0] != ' ' or line[1] != ' ' or line[2] == ' ') return null;
        const payload = line[2..];
        const gop = try seen.getOrPut(arena, payload);
        if (gop.found_existing) return null;
        if (rows.items.len >= row_count) return null;
        rows.appendAssumeCapacity(payload);
        if (next_nl) |pos| {
            rest = rest[pos + 1 ..];
        } else break;
    }
    if (rows.items.len != row_count) return null;
    return .{ .delim = delim, .cols = cols, .rows = rows.items };
}

fn is_mergeable_key(key: []const u8, delim: u8) bool {
    if (key.len == 0 or std.mem.eql(u8, key, "=")) return false;
    if (std.mem.findScalar(u8, key, delim) != null) return false;
    return std.mem.findAny(u8, key, "+\r\n\"[]:") == null;
}

fn pick_in_column(cols: []const u8, delim: u8) ?[]const u8 {
    const candidates = [_][]const u8{ "in", "_in", "_src" };
    for (candidates) |cand| {
        if (!cols_contain(cols, delim, cand)) return cand;
    }
    return null;
}

fn cols_contain(cols: []const u8, delim: u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, cols, delim);
    while (it.next()) |col| {
        if (std.mem.eql(u8, col, name)) return true;
    }
    return false;
}

/// Checks whether two same-schema tables share >= 50% of the smaller table (>= 2 rows) and keep
/// every shared row in the exact same relative order.
fn tables_compatible(arena: Allocator, a: ToonTable, b: ToonTable) Allocator.Error!bool {
    if (a.delim != b.delim or !std.mem.eql(u8, a.cols, b.cols)) return false;
    var pos_b: std.hash_map.String(usize) = .empty;
    try pos_b.ensureTotalCapacity(arena, @intCast(b.rows.len));
    for (b.rows, 0..) |row, i| pos_b.putAssumeCapacity(row, i);

    var shared: usize = 0;
    var last_b: ?usize = null;
    for (a.rows) |row| {
        if (pos_b.get(row)) |idx_b| {
            if (last_b) |prev| {
                if (idx_b <= prev) return false;
            }
            last_b = idx_b;
            shared += 1;
        }
    }
    const smaller = @min(a.rows.len, b.rows.len);
    return shared >= MERGE_OVERLAP_MIN_ROWS and shared * 2 >= smaller;
}

/// Attempts to merge `sections[first_index]` with up to `MERGE_GROUP_MAX - 1` later compatible
/// sections into one Format-F TOON table. Marks merged peers in `emitted` only on byte savings.
fn try_merge_toon_group(
    arena: Allocator,
    sections: []const Section,
    rendered: []const []const u8,
    parsed: []const ?ToonTable,
    emitted: *[SECTIONS_MAX]bool,
    first_index: usize,
) Allocator.Error!?[]const u8 {
    const base = parsed[first_index] orelse return null;
    if (!is_mergeable_key(sections[first_index].key, base.delim)) return null;
    const in_col = pick_in_column(base.cols, base.delim) orelse return null;

    var group: [MERGE_GROUP_MAX]usize = undefined;
    group[0] = first_index;
    var group_len: usize = 1;

    for (first_index + 1..sections.len) |j| {
        if (group_len == MERGE_GROUP_MAX) break;
        if (emitted[j]) continue;
        const cand = parsed[j] orelse continue;
        if (!is_mergeable_key(sections[j].key, base.delim)) continue;
        var all_ok = true;
        for (group[0..group_len]) |g_idx| {
            if (std.mem.eql(u8, rendered[g_idx], rendered[j]) or
                !try tables_compatible(arena, parsed[g_idx].?, cand))
            {
                all_ok = false;
                break;
            }
        }
        if (all_ok) {
            group[group_len] = j;
            group_len += 1;
        }
    }
    if (group_len < 2) return null;

    const merged_rows = (try merge_ordered_rows(arena, parsed, group[0..group_len])) orelse return null;
    const merged_section = try format_merged_section(
        arena,
        sections,
        group[0..group_len],
        base.delim,
        base.cols,
        in_col,
        merged_rows,
    );

    var separate_len: usize = (group_len - 1) * 2;
    for (group[0..group_len]) |idx| {
        separate_len += "=== ".len + sections[idx].key.len + " ===\n".len + rendered[idx].len;
    }
    if (merged_section.len >= separate_len) return null;

    for (group[1..group_len]) |idx| emitted[idx] = true;
    return merged_section;
}

/// Interleaves 2..4 order-consistent tables into one ordered row list tagged by membership bitmask.
/// Returns null if a transitive ordering cycle exists across 3+ tables.
fn merge_ordered_rows(
    arena: Allocator,
    parsed: []const ?ToonTable,
    group: []const usize,
) Allocator.Error!?[]const MergedRow {
    assert(group.len >= 2 and group.len <= MERGE_GROUP_MAX);
    var membership: std.hash_map.String(u4) = .empty;
    var total_rows: usize = 0;
    for (group, 0..) |idx, g| {
        const bit: u4 = @as(u4, 1) << @intCast(g);
        for (parsed[idx].?.rows) |row| {
            const gop = try membership.getOrPut(arena, row);
            gop.value_ptr.* = if (gop.found_existing) (gop.value_ptr.* | bit) else bit;
            total_rows += 1;
        }
    }

    var cursors: [MERGE_GROUP_MAX]usize = @splat(0);
    var merged: std.ArrayList(MergedRow) = .empty;
    try merged.ensureTotalCapacity(arena, total_rows);
    var steps: usize = 0;
    while (steps < total_rows) : (steps += 1) {
        var any_left = false;
        var picked: ?[]const u8 = null;
        for (group, 0..) |idx, g| {
            const rows = parsed[idx].?.rows;
            if (cursors[g] >= rows.len) continue;
            any_left = true;
            const cand = rows[cursors[g]];
            const mask = membership.get(cand).?;
            var ready = true;
            for (group, 0..) |other_idx, h| {
                const bit: u4 = @as(u4, 1) << @intCast(h);
                if ((mask & bit) == 0) continue;
                const other_rows = parsed[other_idx].?.rows;
                if (cursors[h] >= other_rows.len or !std.mem.eql(u8, other_rows[cursors[h]], cand)) {
                    ready = false;
                    break;
                }
            }
            if (ready) {
                picked = cand;
                break;
            }
        }
        if (!any_left) break;
        const row = picked orelse return null;
        const mask = membership.get(row).?;
        for (0..group.len) |h| {
            const bit: u4 = @as(u4, 1) << @intCast(h);
            if ((mask & bit) != 0) cursors[h] += 1;
        }
        merged.appendAssumeCapacity(.{ .mask = mask, .row = row });
    }
    return merged.items;
}

fn format_merged_section(
    arena: Allocator,
    sections: []const Section,
    group: []const usize,
    delim: u8,
    cols: []const u8,
    in_col: []const u8,
    merged_rows: []const MergedRow,
) Allocator.Error![]const u8 {
    assert(group.len >= 2 and group.len <= MERGE_GROUP_MAX);
    const all_mask: u4 = @intCast((@as(usize, 1) << @intCast(group.len)) - 1);
    var counts: [16]usize = @splat(0);
    for (merged_rows) |mr| counts[mr.mask] += 1;

    var buf: std.ArrayList(u8) = .empty;
    var num_buf: [32]u8 = undefined;
    try buf.appendSlice(arena, "=== ");
    for (group, 0..) |idx, g| {
        if (g > 0) try buf.appendSlice(arena, ", ");
        try buf.appendSlice(arena, sections[idx].key);
    }
    try buf.appendSlice(arena, " (");
    var wrote_stat = false;
    if (counts[all_mask] > 0) {
        try buf.appendSlice(arena, std.fmt.bufPrint(&num_buf, "{d}", .{counts[all_mask]}) catch unreachable);
        try buf.appendSlice(arena, if (group.len == 2) " = both" else " = all");
        wrote_stat = true;
    }
    var pop: u4 = @intCast(group.len - 1);
    while (pop >= 1) : (pop -= 1) {
        for (1..16) |m_usize| {
            const m: u4 = @intCast(m_usize);
            if (m == all_mask or @popCount(m) != pop or counts[m] == 0) continue;
            if (wrote_stat) try buf.appendSlice(arena, ", ");
            try buf.appendSlice(arena, std.fmt.bufPrint(&num_buf, "{d} ", .{counts[m]}) catch unreachable);
            try append_mask_label(arena, &buf, sections, group, m);
            wrote_stat = true;
        }
    }
    try buf.appendSlice(arena, ") ===\n[");
    try buf.appendSlice(arena, std.fmt.bufPrint(&num_buf, "{d}", .{merged_rows.len}) catch unreachable);
    if (delim != ',') try buf.append(arena, delim);
    try buf.appendSlice(arena, "]{");
    try buf.appendSlice(arena, in_col);
    try buf.append(arena, delim);
    try buf.appendSlice(arena, cols);
    try buf.appendSlice(arena, "}:");

    for (merged_rows) |mr| {
        try buf.appendSlice(arena, "\n  ");
        if (mr.mask == all_mask) {
            try buf.append(arena, '=');
        } else {
            try append_mask_label(arena, &buf, sections, group, mr.mask);
        }
        try buf.append(arena, delim);
        try buf.appendSlice(arena, mr.row);
    }
    return buf.items;
}

fn append_mask_label(
    arena: Allocator,
    buf: *std.ArrayList(u8),
    sections: []const Section,
    group: []const usize,
    mask: u4,
) Allocator.Error!void {
    var first = true;
    for (group, 0..) |idx, g| {
        const bit: u4 = @as(u4, 1) << @intCast(g);
        if ((mask & bit) == 0) continue;
        if (!first) try buf.append(arena, '+');
        try buf.appendSlice(arena, sections[idx].key);
        first = false;
    }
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

fn test_call_row(ev: *Eval, calls: i64, files: i64, callee: []const u8) Error!Value {
    return test_object(ev, &.{
        .{ "calls", value.int_value(calls) },
        .{ "files", value.int_value(files) },
        .{ "resolved_callee", try value.str_copy(&ev.o, ev.arena, callee) },
    });
}

test "show: merges overlapping same-schema TOON tables into Format F" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    var writers: WriterHost = .{ .text = w, .console = w, .err = w };
    var ev: Eval = undefined;
    try ev.init(arena_state.allocator(), writers.host());
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const r_div = try test_call_row(&ev, 746, 64, "titan.elements.div");
    const r_open = try test_call_row(&ev, 525, 63, "titan.elements.open");
    const r_lbl = try test_call_row(&ev, 375, 53, "titan.label");
    const r_btn = try test_call_row(&ev, 116, 21, "titan.Button.draw");
    const r_kit = try test_call_row(&ev, 43, 19, "ui/ymui/titan/controls/kit_button.draw");
    const r_tog = try test_call_row(&ev, 33, 10, "titan.Toggle.draw");
    const r_ico = try test_call_row(&ev, 15, 10, "titan.IconButton.button");

    const calls_all = try test_list(&ev, &.{ r_div, r_open, r_lbl, r_btn, r_kit, r_tog });
    const calls_ext = try test_list(&ev, &.{ r_div, r_open, r_lbl, r_btn, r_tog, r_ico });
    const map = try test_object(&ev, &.{
        .{ "calls_all", calls_all },
        .{ "calls_ext", calls_ext },
        .{ "total", value.int_value(6) },
    });

    const shown = try show(&ev, map, &buf);
    try std.testing.expect(
        std.mem.find(u8, shown, "=== calls_all, calls_ext (5 = both, 1 calls_all, 1 calls_ext) ===\n") != null,
    );
    try std.testing.expect(std.mem.find(u8, shown, "[7]{in,calls,files,resolved_callee}:\n") != null);
    try std.testing.expect(std.mem.find(u8, shown, "\n  =,746,64,titan.elements.div\n") != null);
    try std.testing.expect(
        std.mem.find(u8, shown, "\n  calls_all,43,19,ui/ymui/titan/controls/kit_button.draw\n") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, shown, "\n  calls_ext,15,10,titan.IconButton.button") != null,
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, shown, "titan.elements.div"));
}

test "show: merges 3 overlapping tables with inline value divergence and avoids `in` collision" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    var writers: WriterHost = .{ .text = w, .console = w, .err = w };
    var ev: Eval = undefined;
    try ev.init(arena_state.allocator(), writers.host());
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const r1 = try test_call_row(&ev, 746, 64, "titan.elements.div");
    const r2 = try test_call_row(&ev, 525, 63, "titan.elements.open");
    const r3 = try test_call_row(&ev, 375, 53, "titan.label");
    const r4 = try test_call_row(&ev, 242, 43, "titan.elements.text");
    const r_btn_all = try test_call_row(&ev, 120, 22, "titan.Button.draw");
    const r_btn_prod = try test_call_row(&ev, 116, 21, "titan.Button.draw");
    const r_wide = try test_call_row(&ev, 116, 31, "titan.Button.wide");

    const t_all = try test_list(&ev, &.{ r1, r2, r3, r4, r_btn_all, r_wide });
    const t_ext = try test_list(&ev, &.{ r1, r2, r3, r4, r_btn_all, r_wide });
    // Modify t_ext slightly so it is not collapsed as identical with t_all.
    const r_ext_only = try test_call_row(&ev, 15, 10, "titan.IconButton.button");
    const t_ext2 = try test_list(&ev, &.{ r1, r2, r3, r4, r_btn_all, r_wide, r_ext_only });
    const t_prod = try test_list(&ev, &.{ r1, r2, r3, r4, r_btn_prod, r_wide });
    _ = t_ext;

    const map = try test_object(&ev, &.{
        .{ "calls_all", t_all },
        .{ "calls_ext", t_ext2 },
        .{ "calls_prod", t_prod },
    });
    const shown = try show(&ev, map, &buf);
    try std.testing.expect(
        std.mem.find(
            u8,
            shown,
            "=== calls_all, calls_ext, calls_prod (5 = all, 1 calls_all+calls_ext, 1 calls_ext, 1 calls_prod) ===\n",
        ) != null,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            shown,
            "\n  calls_all+calls_ext,120,22,titan.Button.draw\n  calls_prod,116,21,titan.Button.draw\n",
        ) != null,
    );

    // Collision on existing column named `in` falls back to `_in`.
    const c1 = try test_object(&ev, &.{
        .{ "in", try value.str_copy(&ev.o, ev.arena, "src/a.zig") },
        .{ "name", try value.str_copy(&ev.o, ev.arena, "alpha_long_symbol_name") },
    });
    const c2 = try test_object(&ev, &.{
        .{ "in", try value.str_copy(&ev.o, ev.arena, "src/b.zig") },
        .{ "name", try value.str_copy(&ev.o, ev.arena, "beta_long_symbol_name") },
    });
    const c3 = try test_object(&ev, &.{
        .{ "in", try value.str_copy(&ev.o, ev.arena, "src/c.zig") },
        .{ "name", try value.str_copy(&ev.o, ev.arena, "gamma_long_symbol_name") },
    });
    const c4 = try test_object(&ev, &.{
        .{ "in", try value.str_copy(&ev.o, ev.arena, "src/d.zig") },
        .{ "name", try value.str_copy(&ev.o, ev.arena, "delta_long_symbol_name") },
    });
    const col_map = try test_object(&ev, &.{
        .{ "a", try test_list(&ev, &.{ c1, c2, c3 }) },
        .{ "b", try test_list(&ev, &.{ c1, c2, c4 }) },
    });
    const col_shown = try show(&ev, col_map, &buf);
    try std.testing.expect(std.mem.find(u8, col_shown, "[4]{_in,in,name}:\n") != null);
}

test "show: refuses table merge on divergent order or low overlap" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const w = &sink.writer;
    var writers: WriterHost = .{ .text = w, .console = w, .err = w };
    var ev: Eval = undefined;
    try ev.init(arena_state.allocator(), writers.host());
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const r1 = try test_call_row(&ev, 746, 64, "titan.elements.div");
    const r2 = try test_call_row(&ev, 525, 63, "titan.elements.open");
    const r3 = try test_call_row(&ev, 375, 53, "titan.label");
    const r4 = try test_call_row(&ev, 242, 43, "titan.elements.text");
    const r5 = try test_call_row(&ev, 116, 21, "titan.Button.draw");
    const r6 = try test_call_row(&ev, 116, 31, "titan.Button.wide");

    // Divergent order of shared rows (r1, r2 vs r2, r1) must stay separate.
    const ord_map = try test_object(&ev, &.{
        .{ "by_calls", try test_list(&ev, &.{ r1, r2, r3, r4 }) },
        .{ "by_files", try test_list(&ev, &.{ r2, r1, r3, r4 }) },
    });
    const ord_shown = try show(&ev, ord_map, &buf);
    try std.testing.expect(std.mem.find(u8, ord_shown, "= both") == null);
    try std.testing.expect(std.mem.find(u8, ord_shown, "by_calls[4]{calls,files,resolved_callee}:") != null);

    // Low overlap (1 of 4 = 25% < 50%) must stay separate.
    const low_map = try test_object(&ev, &.{
        .{ "first", try test_list(&ev, &.{ r1, r2, r3, r4 }) },
        .{ "second", try test_list(&ev, &.{ r1, r5, r6, try test_call_row(&ev, 15, 5, "titan.spacer") }) },
    });
    const low_shown = try show(&ev, low_map, &buf);
    try std.testing.expect(std.mem.find(u8, low_shown, "= both") == null);
    try std.testing.expect(std.mem.find(u8, low_shown, "first[4]{calls,files,resolved_callee}:") != null);
}
