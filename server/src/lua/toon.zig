//! TOON 4.4 documents from values accepted by the JSON codec.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const json = @import("json.zig");
const host = @import("host.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const Error = value.Error;
const Allocator = std.mem.Allocator;

const Out = std.ArrayList(u8);

pub const Delimiter = enum {
    comma,
    tab,
    pipe,

    fn byte(delimiter: Delimiter) u8 {
        return switch (delimiter) {
            .comma => ',',
            .tab => '\t',
            .pipe => '|',
        };
    }
};

pub const Options = struct {
    indent: u8 = 2,
    delimiter: Delimiter = .comma,
    order: enum { encounter, sorted } = .sorted,
    /// When non-zero, a primitive array whose inline length exceeds this limit (or whose string
    /// items contain a line break) writes one `- item` line per item instead of one inline line.
    wrap_array_bytes: u32 = 0,
    /// When true, an array of flat-primitive objects with optional (missing) keys writes as a
    /// TOON tabular array over the union of keys (`null` for missing cells) when the union is
    /// small and at least one key is present on every row.
    allow_optional_fields: bool = false,
    /// When true, short arrays of primitives inside tabular rows stay inline as `[a;b;c]`
    /// (capped at 6 shown items with `+N`) instead of dropping the whole table to multi-line YAML.
    inline_scalar_lists: bool = false,
};

/// Display options for `host.show`: TOON 4.4 with line wrapping on long primitive arrays,
/// optional-field tabular layout for Lua row lists where `nil` omits keys, and inline scalar lists.
pub const SHOW_OPTIONS: Options = .{
    .wrap_array_bytes = 120,
    .allow_optional_fields = true,
    .inline_scalar_lists = true,
};

const Place = enum { field, root, item };
const Kind = enum { primitive, array, object };

fn kind(ev: *const Eval, item: Value) Kind {
    if (item.kind != .table or item.u.t == ev.json_null or value.is_soft_error(&ev.o, item)) {
        return .primitive;
    }
    return if (json.is_object(&ev.o, item.u.t)) .object else .array;
}

fn count(ev: *const Eval, table: TableId) u32 {
    var entries: json.Entries = .{};
    var length: u32 = 0;
    while (entries.next(&ev.o, table)) |_| length += 1;
    return length;
}

/// The input is a value accepted by the JSON codec. Its cardinality and byte limits bound
/// the traversal; the TOON depth limit bounds recursive field and item calls.
pub fn encode(ev: *Eval, input: Value, options: Options) Error!?[]const u8 {
    try eval.force_value_lazy(ev, input);
    var output: Out = .empty;
    const ok = switch (kind(ev, input)) {
        .array => try write_array(ev, &output, input.u.t, options, .root, 1),
        .object => try write_object(ev, &output, input.u.t, options, .root, 0),
        .primitive => try write_value(ev, &output, input, options, true),
    };
    if (!ok) return null;
    return output.items;
}

/// Encodes a JSON-valid Lua table as TOON for model display (`host.show`), returning null when
/// the result would be empty (e.g. an empty object `{}`) or exceeds the TOON depth limit.
pub fn show_value(ev: *Eval, input: Value) Error!?[]const u8 {
    const out = try encode(ev, input, SHOW_OPTIONS) orelse return null;
    if (out.len == 0) return null;
    return out;
}

const Fields = struct {
    entries: json.Entries = .{},
    keys: std.ArrayList(Value) = .empty,
    index: usize = 0,

    fn init(ev: *Eval, table: TableId, options: Options) Error!Fields {
        if (options.order == .encounter) return .{};
        var fields: Fields = .{};
        errdefer fields.deinit(ev.arena);
        var entries: json.Entries = .{};
        while (entries.next(&ev.o, table)) |entry| try fields.keys.append(ev.arena, entry.k);
        std.mem.sort(Value, fields.keys.items, &ev.o, less);
        return fields;
    }

    fn deinit(fields: *Fields, arena: Allocator) void {
        fields.keys.deinit(arena);
    }

    fn less(objects: *const value.Objects, a: Value, b: Value) bool {
        return std.mem.lessThan(u8, value.as_str(objects, a), value.as_str(objects, b));
    }

    fn next(fields: *Fields, ev: *const Eval, table: TableId, opts: Options) ?value.Next {
        if (opts.order == .encounter) return fields.entries.next(&ev.o, table);
        if (fields.index == fields.keys.items.len) return null;
        const key = fields.keys.items[fields.index];
        fields.index += 1;
        return .{ .k = key, .v = value.raw_get(&ev.o, table, key) };
    }
};

fn start_line(ev: *Eval, out: *Out, options: Options, level: u32) Error!void {
    assert(level <= host.TOON_DEPTH_MAX + 2);
    if (out.items.len != 0) try out.append(ev.arena, '\n');
    const indent = if (options.indent == 0) 2 else options.indent;
    try out.appendNTimes(ev.arena, ' ', level * indent);
}

fn bracket(ev: *Eval, out: *Out, length: u32, options: Options, keyed: bool) Error!void {
    try out.print(ev.arena, "[{d}", .{length});
    if (keyed) try out.append(ev.arena, ':');
    if (options.delimiter != .comma) try out.append(ev.arena, options.delimiter.byte());
    try out.append(ev.arena, ']');
}

fn write_object(
    ev: *Eval,
    out: *Out,
    table: TableId,
    options: Options,
    place: Place,
    level: u32,
) Error!bool {
    if (level > host.TOON_DEPTH_MAX) return false;
    if (count(ev, table) >= 2) {
        if (uniform_template(ev, table, options.inline_scalar_lists)) |template| {
            const row = if (place == .root) level + 1 else level;
            return write_tabular(ev, out, table, template, options, true, row);
        }
    }
    if (place == .field) try out.append(ev.arena, ':');
    var fields = try Fields.init(ev, table, options);
    defer fields.deinit(ev.arena);
    while (fields.next(ev, table, options)) |entry| {
        try start_line(ev, out, options, level);
        if (!try write_field(ev, out, entry, options, level + 1)) return false;
    }
    return true;
}

fn write_field(
    ev: *Eval,
    out: *Out,
    entry: value.Next,
    options: Options,
    level: u32,
) Error!bool {
    if (level > host.TOON_DEPTH_MAX) return false;
    if (!try write_key(ev, out, value.as_str(&ev.o, entry.k))) return false;
    switch (kind(ev, entry.v)) {
        .array => return write_array(ev, out, entry.v.u.t, options, .field, level),
        .object => return write_object(ev, out, entry.v.u.t, options, .field, level),
        .primitive => {
            try out.appendSlice(ev.arena, ": ");
            return write_value(ev, out, entry.v, options, false);
        },
    }
}

fn write_array(
    ev: *Eval,
    out: *Out,
    table: TableId,
    options: Options,
    place: Place,
    level: u32,
) Error!bool {
    if (level > host.TOON_DEPTH_MAX) return false;
    const length: u32 = @intCast(value.raw_len(&ev.o, table));
    if (length == 0) {
        switch (place) {
            .field => try out.appendSlice(ev.arena, ": []"),
            .root => try out.appendSlice(ev.arena, "[]"),
            .item => {
                try bracket(ev, out, 0, options, false);
                try out.append(ev.arena, ':');
            },
        }
        return true;
    }
    var scan: json.Entries = .{};
    const primitive = while (scan.next(&ev.o, table)) |entry| {
        if (kind(ev, entry.v) != .primitive) break false;
    } else true;
    if (primitive) {
        const inline_ok = options.wrap_array_bytes == 0 or
            primitive_array_fits(ev, table, options.wrap_array_bytes);
        if (inline_ok) {
            try bracket(ev, out, length, options, false);
            try out.appendSlice(ev.arena, ": ");
            var rows: json.Entries = .{};
            var first = true;
            while (rows.next(&ev.o, table)) |entry| {
                if (!first) try out.append(ev.arena, options.delimiter.byte());
                first = false;
                if (!try write_value(ev, out, entry.v, options, false)) return false;
            }
            return true;
        }
    }
    if (place != .item) {
        if (uniform_template(ev, table, options.inline_scalar_lists)) |template| {
            return write_tabular(ev, out, table, template, options, false, level);
        }
        if (options.allow_optional_fields) {
            if (try write_optional_tabular(ev, out, table, length, options, level)) |ok| return ok;
        }
    }
    try bracket(ev, out, length, options, false);
    try out.append(ev.arena, ':');
    var rows: json.Entries = .{};
    while (rows.next(&ev.o, table)) |entry| {
        try start_line(ev, out, options, level);
        if (!try write_item(ev, out, entry.v, options, level)) return false;
    }
    return true;
}

fn write_item(ev: *Eval, out: *Out, item: Value, options: Options, level: u32) Error!bool {
    if (level >= host.TOON_DEPTH_MAX) return false;
    try out.append(ev.arena, '-');
    switch (kind(ev, item)) {
        .array => {
            try out.append(ev.arena, ' ');
            return write_array(ev, out, item.u.t, options, .item, level + 1);
        },
        .object => {
            var fields = try Fields.init(ev, item.u.t, options);
            defer fields.deinit(ev.arena);
            var first = true;
            while (fields.next(ev, item.u.t, options)) |entry| {
                if (first) {
                    try out.append(ev.arena, ' ');
                } else {
                    try start_line(ev, out, options, level + 1);
                }
                first = false;
                if (!try write_field(ev, out, entry, options, level + 2)) return false;
            }
            return true;
        },
        .primitive => {
            try out.append(ev.arena, ' ');
            return write_value(ev, out, item, options, false);
        },
    }
}

/// True when a primitive array fits within `limit` bytes on one line with no embedded newlines.
fn primitive_array_fits(ev: *const Eval, table: TableId, limit: u32) bool {
    var total: usize = 0;
    var entries: json.Entries = .{};
    while (entries.next(&ev.o, table)) |entry| {
        const added: usize = switch (entry.v.kind) {
            .string => blk: {
                const s = value.as_str(&ev.o, entry.v);
                if (std.mem.findScalar(u8, s, '\n') != null) return false;
                break :blk s.len + 2;
            },
            else => 8,
        };
        total += added;
        if (total > limit) return false;
    }
    return true;
}

const OPTIONAL_COLUMNS_MAX: usize = 16;

/// Writes a tabular TOON array for flat-primitive objects with optional (missing) keys when the
/// union of keys fits `OPTIONAL_COLUMNS_MAX` and at least one key appears in every row. Returns
/// null when the array does not match this shape so the caller falls back to `- item` lines.
fn write_optional_tabular(
    ev: *Eval,
    out: *Out,
    table: TableId,
    length: u32,
    options: Options,
    level: u32,
) Error!?bool {
    if (length < 2) return null;
    var cols: [OPTIONAL_COLUMNS_MAX]Value = undefined;
    var hits: [OPTIONAL_COLUMNS_MAX]u32 = @splat(0);
    var col_count: usize = 0;
    var rows: json.Entries = .{};
    while (rows.next(&ev.o, table)) |entry| {
        if (kind(ev, entry.v) != .object) return null;
        var row_fields: usize = 0;
        var fields: json.Entries = .{};
        while (fields.next(&ev.o, entry.v.u.t)) |field| {
            if (kind(ev, field.v) != .primitive and
                !(options.inline_scalar_lists and is_inline_scalar_list(ev, field.v))) return null;
            row_fields += 1;
            const name = value.as_str(&ev.o, field.k);
            const found: ?usize = for (cols[0..col_count], 0..) |existing, i| {
                if (std.mem.eql(u8, value.as_str(&ev.o, existing), name)) break i;
            } else null;
            if (found) |idx| {
                hits[idx] += 1;
            } else {
                if (col_count == OPTIONAL_COLUMNS_MAX) return null;
                cols[col_count] = field.k;
                hits[col_count] = 1;
                col_count += 1;
            }
        }
        if (row_fields == 0) return null;
    }
    if (col_count == 0) return null;
    var has_common = false;
    for (hits[0..col_count]) |h| {
        if (h == length) {
            has_common = true;
            break;
        }
    }
    if (!has_common) return null;
    if (options.order == .sorted) {
        std.mem.sort(Value, cols[0..col_count], &ev.o, Fields.less);
    }
    try bracket(ev, out, length, options, false);
    try out.append(ev.arena, '{');
    for (cols[0..col_count], 0..) |col, idx| {
        if (idx > 0) try out.append(ev.arena, options.delimiter.byte());
        if (!try write_key(ev, out, value.as_str(&ev.o, col))) return false;
    }
    try out.appendSlice(ev.arena, "}:");
    var emit_rows: json.Entries = .{};
    while (emit_rows.next(&ev.o, table)) |entry| {
        try start_line(ev, out, options, level);
        for (cols[0..col_count], 0..) |col, idx| {
            if (idx > 0) try out.append(ev.arena, options.delimiter.byte());
            const cell = value.raw_get(&ev.o, entry.v.u.t, col);
            if (!try write_value(ev, out, cell, options, false)) return false;
        }
    }
    return true;
}
const INLINE_SCALAR_LIST_SCAN_MAX: u32 = 64;
const INLINE_SCALAR_LIST_SHOW_MAX: u32 = 6;

fn is_inline_scalar_list(ev: *const Eval, v: Value) bool {
    if (kind(ev, v) != .array) return false;
    const len = value.raw_len(&ev.o, v.u.t);
    if (len < 0 or len > INLINE_SCALAR_LIST_SCAN_MAX) return false;
    var entries: json.Entries = .{};
    while (entries.next(&ev.o, v.u.t)) |e| {
        if (kind(ev, e.v) != .primitive) return false;
        if (e.v.kind == .string) {
            const s = value.as_str(&ev.o, e.v);
            if (s.len > 120) return false;
            for (s) |ch| if (ch < 0x20) return false;
        }
    }
    return true;
}

fn write_inline_scalar_list(ev: *Eval, out: *Out, t: TableId, opts: Options) Error!bool {
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(ev.arena, '[');
    var entries: json.Entries = .{};
    var total: u32 = 0;
    var shown: u32 = 0;
    var num_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    while (entries.next(&ev.o, t)) |e| {
        total += 1;
        if (shown < INLINE_SCALAR_LIST_SHOW_MAX) {
            if (shown > 0) try buf.append(ev.arena, ';');
            switch (e.v.kind) {
                .bool => try buf.appendSlice(ev.arena, if (e.v.u.b) "true" else "false"),
                .int => try buf.appendSlice(ev.arena, value.int_text(&num_buf, e.v.u.i)),
                .float => try buf.appendSlice(ev.arena, value.fmt_float(&num_buf, e.v.u.f)),
                .string => try buf.appendSlice(ev.arena, value.as_str(&ev.o, e.v)),
                else => try buf.appendSlice(ev.arena, "null"),
            }
            shown += 1;
        }
    }
    if (total > shown) {
        try buf.print(ev.arena, ";+{d}", .{total - shown});
    }
    try buf.append(ev.arena, ']');
    return write_string(ev, out, buf.items, opts.delimiter, false);
}

fn uniform_template(ev: *const Eval, table: TableId, allow_inline_lists: bool) ?TableId {
    var entries: json.Entries = .{};
    const first = entries.next(&ev.o, table) orelse return null;
    var entry = first;
    while (true) {
        if (!same_shape(ev, first.v, entry.v, 0, allow_inline_lists)) return null;
        entry = entries.next(&ev.o, table) orelse break;
    }
    return first.v.u.t;
}

fn same_shape(ev: *const Eval, template: Value, row: Value, depth: u32, allow_inline_lists: bool) bool {
    if (depth > host.TOON_DEPTH_MAX) return false;
    if (kind(ev, template) != .object or kind(ev, row) != .object) return false;
    const length = count(ev, template.u.t);
    if (length == 0 or count(ev, row.u.t) != length) return false;
    var fields: json.Entries = .{};
    while (fields.next(&ev.o, template.u.t)) |field| {
        const cell = value.raw_get(&ev.o, row.u.t, field.k);
        if (cell.kind == .nil) return false;
        switch (kind(ev, field.v)) {
            .array => {
                if (!allow_inline_lists) return false;
                if (!is_inline_scalar_list(ev, field.v) or !is_inline_scalar_list(ev, cell)) return false;
            },
            .object => if (!same_shape(ev, field.v, cell, depth + 1, allow_inline_lists)) return false,
            .primitive => if (kind(ev, cell) != .primitive) return false,
        }
    }
    return true;
}

fn write_tabular(
    ev: *Eval,
    out: *Out,
    table: TableId,
    template: TableId,
    options: Options,
    keyed: bool,
    level: u32,
) Error!bool {
    const length: u32 = if (keyed) count(ev, table) else @intCast(value.raw_len(&ev.o, table));
    try bracket(ev, out, length, options, keyed);
    if (!try field_list(ev, out, template, options, 0)) return false;
    try out.append(ev.arena, ':');
    const row_order: Options = if (keyed) options else .{ .order = .encounter };
    var rows = try Fields.init(ev, table, row_order);
    defer rows.deinit(ev.arena);
    while (rows.next(ev, table, row_order)) |entry| {
        try start_line(ev, out, options, level);
        if (keyed) {
            if (!try write_key(ev, out, value.as_str(&ev.o, entry.k))) return false;
            try out.appendSlice(ev.arena, ": ");
        }
        var first = true;
        if (!try cells(ev, out, template, entry.v.u.t, options, &first, 0)) return false;
    }
    return true;
}

fn field_list(ev: *Eval, out: *Out, table: TableId, options: Options, depth: u32) Error!bool {
    if (depth > host.TOON_DEPTH_MAX) return false;
    try out.append(ev.arena, '{');
    var fields = try Fields.init(ev, table, options);
    defer fields.deinit(ev.arena);
    var first = true;
    while (fields.next(ev, table, options)) |entry| {
        if (!first) try out.append(ev.arena, options.delimiter.byte());
        first = false;
        if (!try write_key(ev, out, value.as_str(&ev.o, entry.k))) return false;
        if (kind(ev, entry.v) == .object) {
            if (!try field_list(ev, out, entry.v.u.t, options, depth + 1)) return false;
        }
    }
    try out.append(ev.arena, '}');
    return true;
}

fn cells(
    ev: *Eval,
    out: *Out,
    template: TableId,
    row: TableId,
    options: Options,
    first: *bool,
    depth: u32,
) Error!bool {
    if (depth > host.TOON_DEPTH_MAX) return false;
    var fields = try Fields.init(ev, template, options);
    defer fields.deinit(ev.arena);
    while (fields.next(ev, template, options)) |field| {
        const cell = value.raw_get(&ev.o, row, field.k);
        if (kind(ev, field.v) == .object) {
            if (!try cells(ev, out, field.v.u.t, cell.u.t, options, first, depth + 1)) return false;
            continue;
        }
        if (!first.*) try out.append(ev.arena, options.delimiter.byte());
        first.* = false;
        if (!try write_value(ev, out, cell, options, false)) return false;
    }
    return true;
}

fn write_value(ev: *Eval, out: *Out, v: Value, opts: Options, root: bool) Error!bool {
    switch (v.kind) {
        .bool => try out.appendSlice(ev.arena, if (v.u.b) "true" else "false"),
        .int => try out.print(ev.arena, "{d}", .{v.u.i}),
        .float => try write_float(ev.arena, out, v.u.f),
        .string => return write_string(ev, out, value.as_str(&ev.o, v), opts.delimiter, root),
        .table => {
            if (value.is_soft_error(&ev.o, v)) {
                const txt = value.raw_get_str(&ev.o, v.u.t, "text");
                if (txt.kind == .string) {
                    return write_string(ev, out, value.as_str(&ev.o, txt), opts.delimiter, root);
                }
            }
            if (opts.inline_scalar_lists and is_inline_scalar_list(ev, v)) {
                return write_inline_scalar_list(ev, out, v.u.t, opts);
            }
            try out.appendSlice(ev.arena, "null");
        },
        .nil, .function, .thread, .pending => try out.appendSlice(ev.arena, "null"),
    }
    return true;
}

/// write_float: the shortest round-trip digits, plain in [1e-6, 1e21), else d.ddde±x; -0 is
/// 0 and a non-finite number is null (§2, §3).
fn write_float(arena: Allocator, out: *Out, f: f64) Error!void {
    if (!std.math.isFinite(f)) return out.appendSlice(arena, "null");
    if (f == 0) return out.append(arena, '0');
    if (f < 0) try out.append(arena, '-');
    var buf: [64]u8 = undefined;
    const sci = std.mem.print(&buf, "{e}", .{@abs(f)}) catch unreachable; // "1.2345e6"
    const at = std.mem.findScalar(u8, sci, 'e').?;
    const exp = std.fmt.parseInt(i32, sci[at + 1 ..], 10) catch unreachable;
    var digits: [64]u8 = undefined;
    var nd: usize = 0;
    for (sci[0..at]) |c| {
        if (c == '.') continue;
        digits[nd] = c;
        nd += 1;
    }
    while (nd > 1 and digits[nd - 1] == '0') nd -= 1;
    const ds = digits[0..nd];
    const a = @abs(f);
    if (a >= 1e-6 and a < 1e21) {
        const point = exp + 1; // digits before the decimal point
        if (point <= 0) {
            try out.appendSlice(arena, "0.");
            try out.appendNTimes(arena, '0', @intCast(-point));
            try out.appendSlice(arena, ds);
        } else if (point >= nd) {
            try out.appendSlice(arena, ds);
            try out.appendNTimes(arena, '0', @as(usize, @intCast(point)) - nd);
        } else {
            const p: usize = @intCast(point);
            try out.print(arena, "{s}.{s}", .{ ds[0..p], ds[p..] });
        }
        return;
    }
    try out.append(arena, ds[0]);
    if (nd > 1) try out.print(arena, ".{s}", .{ds[1..]});
    try out.print(arena, "{s}{d}", .{ if (exp < 0) "e-" else "e+", @abs(exp) });
}

/// Bytes that force quotes with the active delimiter (§7.2).
fn quote_byte(c: u8, delimiter: Delimiter) bool {
    return c < 0x20 or c == ':' or c == '"' or c == '\\' or c == '[' or c == ']' or c == '{' or
        c == '}' or c == delimiter.byte();
}

/// write_string: a string value, quoted when §7.2 requires it; false when not valid UTF-8.
fn write_string(
    ev: *Eval,
    out: *Out,
    s: []const u8,
    delimiter: Delimiter,
    root: bool,
) Error!bool {
    var quote = false;
    var high = false;
    for (s) |c| {
        if (quote_byte(c, delimiter)) quote = true;
        if (c >= 0x80) high = true;
    }
    if (high and !std.unicode.utf8ValidateSlice(s)) return false;
    if (quote or quote_needed(s, root)) {
        try write_quoted(ev.arena, out, s);
    } else {
        try out.appendSlice(ev.arena, s);
    }
    return true;
}

/// quote_needed: the §7.2 conditions beyond the byte classes.
fn quote_needed(s: []const u8, root: bool) bool {
    if (root and std.mem.startsWith(u8, s, "\u{FEFF}")) return true;
    if (s.len == 0) return true;
    switch (s[0]) {
        ' ', '\t', '-', '#' => return true,
        else => {},
    }
    switch (s[s.len - 1]) {
        ' ', '\t' => return true,
        else => {},
    }
    for ([_][]const u8{ "true", "false", "null" }) |w| if (std.mem.eql(u8, s, w)) return true;
    return numeric_like(s);
}

fn skip_digits(s: []const u8, i: *usize) bool {
    const start = i.*;
    while (i.* < s.len and s[i.*] >= '0' and s[i.*] <= '9') i.* += 1;
    return i.* > start;
}

/// /^[+-]?[0-9]+(?:\.[0-9]+)?(?:e[+-]?[0-9]+)?$/i
fn numeric_like(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    if (!skip_digits(s, &i)) return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        if (!skip_digits(s, &i)) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        if (!skip_digits(s, &i)) return false;
    }
    return i == s.len;
}

/// write_key: bare when it matches /^[A-Za-z_][A-Za-z0-9_.]*$/, else quoted (§7.3).
fn write_key(ev: *Eval, out: *Out, k: []const u8) Error!bool {
    if (key_bare(k)) {
        try out.appendSlice(ev.arena, k);
        return true;
    }
    if (!std.unicode.utf8ValidateSlice(k)) return false;
    try write_quoted(ev.arena, out, k);
    return true;
}

fn key_bare(k: []const u8) bool {
    if (k.len == 0) return false;
    for (k, 0..) |c, i| {
        switch (c) {
            'A'...'Z', 'a'...'z', '_' => {},
            '0'...'9', '.' => if (i == 0) return false,
            else => return false,
        }
    }
    return true;
}

/// write_quoted: "s" with the §7.1 escapes, \u00xx (lowercase hex) for other controls.
fn write_quoted(arena: Allocator, out: *Out, s: []const u8) Error!void {
    const hex = "0123456789abcdef";
    try out.append(arena, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0...8, 0x0b, 0x0c, 0x0e...0x1f => try out.appendSlice(
                arena,
                &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] },
            ),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
}

test "an array of like objects shows as a TOON table" {
    const engine = @import("engine.zig");
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(gpa);
    defer console.deinit();
    const script =
        \\print({{b = "x y", a = 1}, {a = 2.5, b = "1"}})
        \\print({{p = {x = 1, y = 2}, n = "-a"}, {p = {x = 3, y = 1e30}, n = ""}})
        \\print({{a = 1}, {b = 2}})
    ;
    _ = try engine.run_to(gpa, script, &out.writer, &console.writer);
    try std.testing.expectEqualStrings(
        \\[2]{a,b}:
        \\  1,x y
        \\  2.5,"1"
        \\[2]{n,p{x,y}}:
        \\  "-a",1,2
        \\  "",3,1e+30
        \\[2]:
        \\  - a: 1
        \\  - b: 2
        \\
    , out.written());
}

/// An evaluator with no script, for the depth limit tests.
fn test_eval(arena: Allocator, ev: *Eval, sink: *std.Io.Writer) !void {
    var w: host.WriterHost = .{ .text = sink, .console = sink, .err = sink };
    try ev.init(arena, w.host());
}

// no reference test: git grep -nE 'DEPTH_MAX|Too_Deep' -- src/toon/*_test.odin
test "the field list stops at the TOON depth limit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(arena_state.allocator(), &ev, &sink.writer);
    const t = try value.new_table(&ev.o, ev.arena, 0, .object);
    var out: Out = .empty;
    try std.testing.expect(try field_list(&ev, &out, t, .{}, host.TOON_DEPTH_MAX));
    try std.testing.expect(!try field_list(&ev, &out, t, .{}, host.TOON_DEPTH_MAX + 1));
}

// no reference test: git grep -nE 'DEPTH_MAX|Too_Deep' -- src/toon/*_test.odin
test "the cells stop at the TOON depth limit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(arena_state.allocator(), &ev, &sink.writer);
    const t = try value.new_table(&ev.o, ev.arena, 0, .object);
    var out: Out = .empty;
    var first = true;
    try std.testing.expect(try cells(&ev, &out, t, t, .{}, &first, host.TOON_DEPTH_MAX));
    try std.testing.expect(!try cells(&ev, &out, t, t, .{}, &first, host.TOON_DEPTH_MAX + 1));
}

/// A table tagged as a tool result with `text` as its text.
fn text_result(ev: *Eval, text: []const u8) !Value {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, t, "text", try value.str_copy(&ev.o, ev.arena, text));
    try value.raw_set_str(&ev.o, ev.arena, t, "ok", value.bool_value(true));
    ev.o.tables.items(.meta)[@backingInt(t)] = .text;
    return value.table_value(t);
}

test "a list of tool results shows their texts with no JSON escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(arena_state.allocator(), &ev, &sink.writer);
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const list = try value.new_table(&ev.o, ev.arena, 0, .none);
    const items = [_]Value{
        try text_result(&ev, "a.zig\n1\tconst a = \"x\";"),
        try value.str_copy(&ev.o, ev.arena, "note"),
        try text_result(&ev, "b.zig\n1\tb"),
    };
    for (items, 1..) |item, index| {
        try value.raw_set(&ev.o, ev.arena, list, value.int_value(@intCast(index)), item);
    }
    try std.testing.expectEqualStrings(
        "a.zig\n1\tconst a = \"x\";\n\nnote\n\nb.zig\n1\tb",
        try host.show(&ev, value.table_value(list), &buf),
    );

    // A list with a value that is not a text falls through to TOON list display.
    try value.raw_set(&ev.o, ev.arena, list, value.int_value(4), value.int_value(7));
    const mixed = try host.show(&ev, value.table_value(list), &buf);
    try std.testing.expect(std.mem.startsWith(u8, mixed, "[4]:\n  - "));

    // A short list of strings shows as a compact TOON array.
    const strings = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set(&ev.o, ev.arena, strings, value.int_value(1), items[1]);
    try std.testing.expectEqualStrings(
        "[1]: note",
        try host.show(&ev, value.table_value(strings), &buf),
    );
}

test "a named map of tool results shows sorted sections with no JSON escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(arena_state.allocator(), &ev, &sink.writer);
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;

    const map = try value.new_table(&ev.o, ev.arena, 0, .none);
    const status = try text_result(&ev, " M \"a b\".zig\n?? c.zig");
    try value.raw_set_str(&ev.o, ev.arena, map, "status", status);
    try value.raw_set_str(&ev.o, ev.arena, map, "files", try text_result(&ev, "a.zig\nb.zig"));
    try value.raw_set_str(&ev.o, ev.arena, map, "count", value.int_value(2));
    try value.raw_set_str(&ev.o, ev.arena, map, "ok", value.bool_value(true));
    try std.testing.expectEqualStrings(
        "=== count ===\n2\n\n=== files ===\na.zig\nb.zig\n\n=== ok ===\ntrue\n\n" ++
            "=== status ===\n M \"a b\".zig\n?? c.zig",
        try host.show(&ev, value.table_value(map), &buf),
    );

    // A plain table as a value is a section too, as show gives it (host.zig show_sections).
    const plain = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, plain, "n", value.int_value(1));
    try value.raw_set_str(&ev.o, ev.arena, map, "plain", value.table_value(plain));
    try std.testing.expectEqualStrings(
        "=== count ===\n2\n\n=== files ===\na.zig\nb.zig\n\n=== ok ===\ntrue\n\n" ++
            "=== plain ===\nn: 1\n\n=== status ===\n M \"a b\".zig\n?? c.zig",
        try host.show(&ev, value.table_value(map), &buf),
    );
}

test "plain tables show as TOON, wrapping long arrays and aligning optional-field rows" {
    const engine = @import("engine.zig");
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(gpa);
    defer console.deinit();
    const script =
        \\print({{n = 1, name = "a"}, {n = 2, name = "b"}})
        \\print({a = 1, b = {2, 3}, c = "x"})
        \\print({name = "a", ok = true})
        \\print({"a", "b"})
        \\print({})
        \\print({
        \\  {path = "a.zig", line = 10, kind = "fn", symbol = "foo"},
        \\  {path = "b.zig", line = 20},
        \\})
        \\print({
        \\  string.rep("x", 70),
        \\  string.rep("y", 70),
        \\})
    ;
    _ = try engine.run_to(gpa, script, &out.writer, &console.writer);
    try std.testing.expectEqualStrings(
        \\[2]{n,name}:
        \\  1,a
        \\  2,b
        \\a: 1
        \\b[2]: 2,3
        \\c: x
        \\name: a
        \\ok: true
        \\[2]: a,b
        \\{}
        \\[2]{kind,line,path,symbol}:
        \\  fn,10,a.zig,foo
        \\  null,20,b.zig,null
        \\[2]:
        \\  - xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
        \\  - yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy
        \\
    , out.written());
}

// reference: src/toon/encode_test.odin:127
test "reference contract: TOON rejects an encoded surrogate" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(memory.allocator(), &ev, &sink.writer);
    var output: Out = .empty;
    const string = try value.str_copy(&ev.o, ev.arena, "a\xed\xa0\x80b");
    try std.testing.expectEqual(false, try write_value(&ev, &output, string, .{}, true));
}

// reference: src/toon/encode_test.odin:134
test "reference contract: TOON numbers" {
    const cases = [_]struct { number: f64, expected: []const u8 }{
        .{ .number = 1e6, .expected = "1000000" },
        .{ .number = 1e-6, .expected = "0.000001" },
        .{ .number = 1e-7, .expected = "1e-7" },
        .{ .number = 1e21, .expected = "1e+21" },
        .{ .number = 1.5e300, .expected = "1.5e+300" },
        .{ .number = -0.0, .expected = "0" },
        .{ .number = 0.30000000000000004, .expected = "0.30000000000000004" },
        .{ .number = 123.456, .expected = "123.456" },
        .{ .number = -2.5e-8, .expected = "-2.5e-8" },
        .{ .number = 1e20, .expected = "100000000000000000000" },
    };
    const gpa = std.testing.allocator;
    var output: Out = .empty;
    defer output.deinit(gpa);
    for (cases) |case| {
        output.clearRetainingCapacity();
        try write_float(gpa, &output, case.number);
        try std.testing.expectEqualStrings(case.expected, output.items);
    }
}

// reference: src/toon/encode_test.odin:16
test "reference contract: TOON conformance" {
    const fixtures = [_][]const u8{
        @embedFile("testdata/toon/encode/arrays-nested.json"),
        @embedFile("testdata/toon/encode/arrays-objects.json"),
        @embedFile("testdata/toon/encode/arrays-primitive.json"),
        @embedFile("testdata/toon/encode/arrays-tabular.json"),
        @embedFile("testdata/toon/encode/delimiters.json"),
        @embedFile("testdata/toon/encode/objects-keyed.json"),
        @embedFile("testdata/toon/encode/objects.json"),
        @embedFile("testdata/toon/encode/primitives.json"),
        @embedFile("testdata/toon/encode/whitespace.json"),
    };
    const case_count_max = 160;
    var total: u32 = 0;
    for (fixtures) |fixture| {
        var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer memory.deinit();
        var sink: std.Io.Writer.Discarding = .init(&.{});
        var ev: Eval = undefined;
        try test_eval(memory.allocator(), &ev, &sink.writer);
        ev.json_null = try value.new_table(&ev.o, ev.arena, 0, .none);
        const document = try test_decode(&ev, fixture);
        const list = value.raw_get_str(&ev.o, document.u.t, "tests");
        try std.testing.expectEqual(.table, list.kind);
        const case_count: usize = @intCast(value.raw_len(&ev.o, list.u.t));
        try std.testing.expect(case_count <= case_count_max - total);
        total += @intCast(case_count);
        for (1..case_count + 1) |index| {
            const case = value.raw_get(&ev.o, list.u.t, value.int_value(@intCast(index)));
            try test_fixture(&ev, case.u.t);
        }
    }
    try std.testing.expectEqual(case_count_max, total);
}

fn test_fixture(ev: *Eval, case: TableId) !void {
    var options: Options = .{ .order = .encounter };
    const settings = value.raw_get_str(&ev.o, case, "options");
    if (settings.kind == .table) {
        const delimiter = value.raw_get_str(&ev.o, settings.u.t, "delimiter");
        if (delimiter.kind == .string) {
            const names = std.StaticStringMap(Delimiter).initComptime(.{
                .{ "\t", .tab }, .{ "|", .pipe },
            });
            options.delimiter = names.get(value.as_str(&ev.o, delimiter)) orelse .comma;
        }
        const indent = value.raw_get_str(&ev.o, settings.u.t, "indentSize");
        if (indent.kind == .int) options.indent = @intCast(indent.u.i);
        if (indent.kind == .float) options.indent = @intFromFloat(indent.u.f);
    }
    const input = value.raw_get_str(&ev.o, case, "input");
    const expected = value.raw_get_str(&ev.o, case, "expected");
    try std.testing.expectEqual(.string, expected.kind);
    const actual = (try encode(ev, input, options)) orelse return error.FixtureEncodeFailed;
    try std.testing.expectEqualStrings(value.as_str(&ev.o, expected), actual);
}

// reference: src/toon/encode_test.odin:116
test "reference contract: TOON sorts object keys" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(memory.allocator(), &ev, &sink.writer);
    const input = try test_decode(&ev,
        \\{"b": [{"y": 1, "x": "a,b"}, {"x": "c", "y": 2.5}], "a": {}}
    );
    const actual = (try encode(&ev, input, .{})) orelse return error.FixtureEncodeFailed;
    try std.testing.expectEqualStrings("a:\nb[2]{x,y}:\n  \"a,b\",1\n  c,2.5", actual);
}

fn test_decode(ev: *Eval, source: []const u8) !Value {
    const input = try value.str_copy(&ev.o, ev.arena, source);
    return switch (try json.decode_text(ev, input, input.n)) {
        .ok => |decoded| decoded,
        .err => |failure| {
            std.debug.print("{s}\n", .{failure});
            return error.FixtureDecodeFailed;
        },
    };
}

// reference: src/toon/property_test.odin:117
test "reference contract: TOON random values" {
    const rounds_max = 3000;
    var random: PropertyRandom = .init(1);
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    for (0..rounds_max) |round| {
        _ = memory.reset(.retain_capacity);
        var ev: Eval = undefined;
        try test_eval(memory.allocator(), &ev, &sink.writer);
        ev.json_null = try value.new_table(&ev.o, ev.arena, 0, .none);
        const input = try property_value(&ev, &random, 0);
        var options: Options = .{
            .indent = @intCast(2 + 2 * (round % 2)),
            .delimiter = switch (round % 3) {
                0 => .comma,
                1 => .tab,
                2 => .pipe,
                else => unreachable,
            },
        };
        const sorted = (try encode(&ev, input, options)) orelse return error.FixtureEncodeFailed;
        const tree = try property_sorted_tree(&ev, input, 0);
        options.order = .encounter;
        const ordered = (try encode(&ev, tree, options)) orelse return error.FixtureEncodeFailed;
        try std.testing.expectEqualStrings(sorted, ordered);
        try property_lines(sorted, options.indent);
    }
}

const PROPERTY_DEPTH_MAX = 4;
const PROPERTY_FIELDS_MAX = 3;
const PROPERTY_STRINGS = [_][]const u8{
    "", " ", "a", "b c", "-", "-x", "#x", "x:y", "a,b", "a|b", "t\tab", "n\nl", "c\x01",
} ++ [_][]const u8{
    "q\"", "s\\", "true",      "null", "05", "1e3", "-2.5",
    "é",
    "[x]", "{}",  "\u{00a0}x",
} ++ [_][]const u8{ "\u{FEFF}bom", " lead", "trail ", "x.y_z", "日本" };
const PROPERTY_KEYS = [_][]const u8{
    "id",  "name", "a.b", "_x", "9", "my-key", "", "k:v",
    "é",
    "x y",
};

fn property_value(ev: *Eval, random: *PropertyRandom, depth: u32) PropertyError!Value {
    if (depth >= PROPERTY_DEPTH_MAX) return property_primitive(ev, random);
    switch (try random.below(10, .wide)) {
        5, 6, 7 => |choice| {
            const table = try value.new_table(&ev.o, ev.arena, 0, .array);
            const uniform = choice == 7;
            const fields = if (uniform) 1 + try random.below(3, .wide) else 0;
            const length = @intFromBool(uniform) + try random.below(4, .wide);
            for (0..length) |index| {
                const item = if (uniform)
                    try property_object(ev, random, depth + 1, fields, true)
                else
                    try property_value(ev, random, depth + 1);
                const key = value.int_value(@intCast(index + 1));
                try value.raw_set(&ev.o, ev.arena, table, key, item);
            }
            return value.table_value(table);
        },
        8, 9 => {
            const fields = try random.below(4, .wide);
            const uniform = try random.below(2, .wide) == 0;
            return property_object(ev, random, depth, fields, uniform);
        },
        else => return property_primitive(ev, random),
    }
}

fn property_object(
    ev: *Eval,
    random: *PropertyRandom,
    depth: u32,
    fields: u32,
    uniform: bool,
) PropertyError!Value {
    assert(fields <= PROPERTY_FIELDS_MAX);
    var keys = PROPERTY_KEYS;
    if (uniform) {
        for (0..fields) |offset| {
            const index = fields - 1 - offset;
            if (index == 0) break;
            const other = try random.below(@intCast(index + 1), .narrow);
            std.mem.swap([]const u8, &keys[index], &keys[other]);
        }
    }
    const table = try value.new_table(&ev.o, ev.arena, 0, .object);
    for (0..fields) |index| {
        const key = keys[if (uniform) index else try random.below(keys.len, .wide)];
        const item = if (uniform and depth > 2)
            try property_primitive(ev, random)
        else
            try property_value(ev, random, depth + 1);
        try value.raw_set_str(&ev.o, ev.arena, table, key, item);
    }
    return value.table_value(table);
}

fn property_primitive(ev: *Eval, random: *PropertyRandom) PropertyError!Value {
    return switch (try random.below(5, .wide)) {
        0 => value.table_value(ev.json_null),
        1 => if (try random.below(2, .wide) == 0) value.TRUE else value.FALSE,
        2 => blk: {
            const bits: i64 = @bitCast(random.next());
            break :blk value.int_value(bits >> @as(u6, @intCast(try random.below(64, .wide))));
        },
        3 => value.float_value(if (try random.below(2, .wide) == 0)
            random.range(1e6)
        else
            @bitCast(random.next())),
        else => text: {
            const index = try random.below(PROPERTY_STRINGS.len, .wide);
            break :text value.str_copy(&ev.o, ev.arena, PROPERTY_STRINGS[index]);
        },
    };
}

// A separate value tree stores object fields in byte order, as the tree encoder expects.
fn property_sorted_tree(ev: *Eval, input: Value, depth: u32) PropertyError!Value {
    const shape = kind(ev, input);
    if (shape == .primitive) return input;
    if (depth > PROPERTY_DEPTH_MAX) return error.FixtureDepth;
    const child_count_max = 4;
    var children: [child_count_max]value.Next = undefined;
    var entries: json.Entries = .{};
    var length: usize = 0;
    while (entries.next(&ev.o, input.u.t)) |entry| {
        if (length == children.len) return error.FixtureCardinality;
        children[length] = entry;
        length += 1;
    }
    if (shape == .object) std.mem.sort(value.Next, children[0..length], &ev.o, property_key_less);
    const meta: value.Meta = if (shape == .object) .object else .array;
    const table = try value.new_table(&ev.o, ev.arena, 0, meta);
    for (children[0..length]) |child| {
        const result = try property_sorted_tree(ev, child.v, depth + 1);
        try value.raw_set(&ev.o, ev.arena, table, child.k, result);
    }
    return value.table_value(table);
}

fn property_key_less(objects: *const value.Objects, a: value.Next, b: value.Next) bool {
    return std.mem.order(u8, value.as_str(objects, a.k), value.as_str(objects, b.k)) == .lt;
}

fn property_lines(text: []const u8, indent: u8) error{TestUnexpectedResult}!void {
    if (text.len == 0) return;
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.findScalar(u8, text, '\r') == null);
    try std.testing.expect(text[text.len - 1] != '\n');
    var lines = std.mem.splitScalar(u8, text, '\n');
    var previous: usize = 0;
    while (lines.next()) |line| {
        try std.testing.expect(line.len != 0);
        try std.testing.expect(line[line.len - 1] != ' ');
        try std.testing.expect(line[line.len - 1] != '\t');
        const spaces = line.len - std.mem.trimStart(u8, line, " ").len;
        try std.testing.expect(spaces % indent == 0);
        try std.testing.expect(spaces < line.len);
        try std.testing.expect(line[spaces] != '\t');
        try std.testing.expect(line[spaces] != '#');
        const level = @divExact(spaces, indent);
        try std.testing.expect(level <= previous + 2);
        previous = level;
    }
}

// reference: src/toon/property_test.odin:147
test "reference contract: TOON random numbers" {
    const rounds_max = 200000;
    var random: PropertyRandom = .init(2);
    const gpa = std.testing.allocator;
    var output: Out = .empty;
    defer output.deinit(gpa);
    for (0..rounds_max) |round| {
        const number: f64 = if (round % 2 == 0) @bitCast(random.next()) else scaled: {
            const base = random.range(1e7);
            const exponent: i32 = @intCast(try random.below(40, .wide));
            break :scaled base * std.math.pow(f64, 10, @floatFromInt(exponent - 20));
        };
        if (!std.math.isFinite(number)) continue;
        output.clearRetainingCapacity();
        try write_float(gpa, &output, number);
        const text = output.items;
        try std.testing.expectEqual(number, try std.fmt.parseFloat(f64, text));
        try std.testing.expect(property_number(text));
        const plain = number == 0 or (@abs(number) >= 1e-6 and @abs(number) < 1e21);
        try std.testing.expectEqual(plain, std.mem.findScalar(u8, text, 'e') == null);
    }
}

fn property_number(text: []const u8) bool {
    var index: usize = 0;
    if (index < text.len and text[index] == '-') index += 1;
    const start = index;
    if (!skip_digits(text, &index)) return false;
    if (text[start] == '0' and index - start > 1) return false;
    if (index < text.len and text[index] == '.') {
        index += 1;
        if (!skip_digits(text, &index) or text[index - 1] == '0') return false;
    }
    if (index < text.len and text[index] == 'e') {
        index += 1;
        if (index < text.len and (text[index] == '+' or text[index] == '-')) index += 1;
        if (!skip_digits(text, &index)) return false;
    }
    return index == text.len;
}

const PropertyError = Error || error{ FixtureDepth, FixtureCardinality, FixtureRandomExhausted };

// ChaCha8Rand supplies the same seeded bit stream on all test platforms. It interleaves
// words from four blocks, omits the standard constants and counter from feed-forward,
// and reserves the last 32 bytes of each block group for the next key.
const PropertyRandom = struct {
    const Cipher = std.crypto.stream.chacha.ChaCha8IETF;
    const GROUPS = 4;
    const LANES = 4;
    const WORDS = 16;
    const BUFFER_SIZE = GROUPS * LANES * WORDS * @sizeOf(u32);
    const OUTPUT_SIZE = BUFFER_SIZE - Cipher.key_length;
    const SIGMA = [_]u32{ 0x61707865, 0x3320646e, 0x79622d32, 0x6b206574 };

    buffer: [BUFFER_SIZE]u8 = @splat(0),
    offset: u16 = OUTPUT_SIZE,

    fn init(seed: u64) PropertyRandom {
        var random: PropertyRandom = .{};
        std.mem.writeInt(u64, random.buffer[OUTPUT_SIZE..][0..8], seed, .little);
        return random;
    }

    fn refill(random: *PropertyRandom) void {
        var blocks: [BUFFER_SIZE]u8 = undefined;
        Cipher.stream(&blocks, 0, random.buffer[OUTPUT_SIZE..].*, @splat(0));
        for (0..GROUPS) |group| {
            for (0..LANES) |lane| {
                const block = group * LANES + lane;
                for (0..WORDS) |word| {
                    const source = (block * WORDS + word) * @sizeOf(u32);
                    const target = ((group * WORDS + word) * LANES + lane) * @sizeOf(u32);
                    const correction: u32 = switch (word) {
                        0...3 => SIGMA[word],
                        12 => @intCast(block),
                        else => 0,
                    };
                    const bits = std.mem.readInt(u32, blocks[source..][0..4], .little);
                    const target_word = random.buffer[target..][0..4];
                    std.mem.writeInt(u32, target_word, bits -% correction, .little);
                }
            }
        }
        random.offset = 0;
    }

    fn next(random: *PropertyRandom) u64 {
        if (random.offset == OUTPUT_SIZE) random.refill();
        const bits = std.mem.readInt(u64, random.buffer[random.offset..][0..8], .little);
        random.offset += 8;
        return bits;
    }

    fn below(random: *PropertyRandom, limit: u32, width: enum { narrow, wide }) PropertyError!u32 {
        const bits: u6 = switch (width) {
            .narrow => 31,
            .wide => 63,
        };
        const size = @as(u64, 1) << bits;
        const upper = size - size % limit;
        const retries_max = 16;
        for (0..retries_max) |_| {
            const draw = random.next() & (size - 1);
            if (draw < upper) return @intCast(draw % limit);
        }
        return error.FixtureRandomExhausted;
    }

    fn range(random: *PropertyRandom, high: f64) f64 {
        const numerator: f64 = @floatFromInt(random.next() & ((1 << 53) - 1));
        const result = (2 * high) * (numerator / (1 << 53)) - high;
        return if (result >= high) std.math.nextAfter(f64, high, -high) else result;
    }
};

test "toon: SHOW_OPTIONS renders inline scalar lists inside compact tabular rows" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ev: Eval = undefined;
    var sink: std.Io.Writer.Allocating = .init(arena);
    var w: host.WriterHost = .{ .text = &sink.writer, .console = &sink.writer, .err = &sink.writer };
    try ev.init(arena, w.host());

    const rows = try value.new_table(&ev.o, arena, 2, .array);
    for (0..2) |idx| {
        const row = try value.new_table(&ev.o, arena, 2, .object);
        try value.raw_set_str(&ev.o, arena, row, "leaf", try value.str_copy(&ev.o, arena, if (idx == 0) "hex" else "div"));
        const files = try value.new_table(&ev.o, arena, 2, .array);
        try value.raw_set(&ev.o, arena, files, value.int_value(1), try value.str_copy(&ev.o, arena, "ui/a.zig"));
        try value.raw_set(&ev.o, arena, files, value.int_value(2), try value.str_copy(&ev.o, arena, "ui/b.zig"));
        try value.raw_set_str(&ev.o, arena, row, "files", value.table_value(files));
        try value.raw_set(&ev.o, arena, rows, value.int_value(@intCast(idx + 1)), value.table_value(row));
    }

    const compact = (try encode(&ev, value.table_value(rows), SHOW_OPTIONS)).?;
    try testing.expectEqualStrings(
        "[2]{files,leaf}:\n  \"[ui/a.zig;ui/b.zig]\",hex\n  \"[ui/a.zig;ui/b.zig]\",div",
        compact,
    );
    // Strict TOON 4.4 default stays unchanged (inline_scalar_lists = false).
    const strict = (try encode(&ev, value.table_value(rows), .{})).?;
    try testing.expect(std.mem.find(u8, strict, "- files[2]:") != null);
}
