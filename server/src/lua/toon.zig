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
};

const Place = enum { field, root, item };
const Kind = enum { primitive, array, object };

fn kind(ev: *const Eval, item: Value) Kind {
    if (item.kind != .table or item.u.t == ev.json_null) return .primitive;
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
    var output: Out = .empty;
    const ok = switch (kind(ev, input)) {
        .array => try write_array(ev, &output, input.u.t, options, .root, 1),
        .object => try write_object(ev, &output, input.u.t, options, .root, 0),
        .primitive => try write_value(ev, &output, input, options, true),
    };
    if (!ok) return null;
    return output.items;
}

/// The display uses TOON only for an array with a tabular header.
pub fn show_table(ev: *Eval, table: TableId) Error!?[]const u8 {
    if (kind(ev, value.table_value(table)) != .array) return null;
    const template = uniform_template(ev, table) orelse return null;
    var output: Out = .empty;
    if (!try write_tabular(ev, &output, table, template, .{}, false, 1)) return null;
    return output.items;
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
        if (uniform_template(ev, table)) |template| {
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
    if (place != .item) {
        if (uniform_template(ev, table)) |template| {
            return write_tabular(ev, out, table, template, options, false, level);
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

fn uniform_template(ev: *const Eval, table: TableId) ?TableId {
    var entries: json.Entries = .{};
    const first = entries.next(&ev.o, table) orelse return null;
    var entry = first;
    while (true) {
        if (!same_shape(ev, first.v, entry.v, 0)) return null;
        entry = entries.next(&ev.o, table) orelse break;
    }
    return first.v.u.t;
}

fn same_shape(ev: *const Eval, template: Value, row: Value, depth: u32) bool {
    if (depth > host.TOON_DEPTH_MAX) return false;
    if (kind(ev, template) != .object or kind(ev, row) != .object) return false;
    const length = count(ev, template.u.t);
    if (length == 0 or count(ev, row.u.t) != length) return false;
    var fields: json.Entries = .{};
    while (fields.next(&ev.o, template.u.t)) |field| {
        const cell = value.raw_get(&ev.o, row.u.t, field.k);
        if (cell.kind == .nil) return false;
        switch (kind(ev, field.v)) {
            .array => return false,
            .object => if (!same_shape(ev, field.v, cell, depth + 1)) return false,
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
        .nil, .function, .table, .thread, .pending => try out.appendSlice(ev.arena, "null"),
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

/// Bytes that force quotes with the comma delimiter (§7.2), and non-ASCII.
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
        \\[{"a":1},{"b":2}]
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
