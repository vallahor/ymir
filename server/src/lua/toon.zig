//! The TOON display of an array of like objects (TOON spec 4.4), the part `show` uses: a root array
//! whose items are objects of one shape (host.zig tabular) as `[N]{a,b{c}}:` and one row per item,
//! keys sorted, comma delimiter, indent 2. The values are read from the tables (a Lua integer is a
//! JSON integer, a float a JSON float).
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

/// The TOON text of tabular array t, or null when a string is not valid UTF-8 (the display
/// keeps the JSON).
pub fn show_table(ev: *Eval, t: TableId) Error!?[]const u8 {
    const o = &ev.o;
    const n: usize = @intCast(value.raw_len(o, t));
    assert(n > 0);
    const template = value.raw_get(o, t, value.int_value(1));
    assert(template.kind == .table);
    var out: Out = .empty;
    try out.print(ev.arena, "[{d}]", .{n});
    if (!try field_list(ev, &out, template.u.t, 0)) return null;
    try out.append(ev.arena, ':');
    for (1..n + 1) |i| {
        try out.appendSlice(ev.arena, "\n  ");
        const item = value.raw_get(o, t, value.int_value(@intCast(i)));
        var first = true;
        if (!try cells(ev, &out, template.u.t, item.u.t, &first, 0)) return null;
    }
    return out.items;
}

/// The keys of object t, sorted by bytes (keys_sort).
fn sorted_keys(ev: *Eval, t: TableId) Error![]Value {
    var keys: std.ArrayList(Value) = .empty;
    var it: json.Entries = .{};
    while (it.next(&ev.o, t)) |e| try keys.append(ev.arena, e.k);
    const Ctx = struct {
        o: *const value.Objects,
        fn less(c: @This(), a: Value, b: Value) bool {
            return std.mem.lessThan(u8, value.as_str(c.o, a), value.as_str(c.o, b));
        }
    };
    std.mem.sort(Value, keys.items, Ctx{ .o = &ev.o }, Ctx.less);
    return keys.items;
}

fn is_object(ev: *Eval, v: Value) bool {
    return v.kind == .table and v.u.t != ev.json_null and json.is_object(&ev.o, v.u.t);
}

/// write_field_list: {a,b{c,d}} (§9.3). The depth is bounded by the JSON depth limit.
/// Past host.TOON_DEPTH_MAX: false (the shape check stops there first).
fn field_list(ev: *Eval, out: *Out, t: TableId, depth: u32) Error!bool {
    if (depth > host.TOON_DEPTH_MAX) return false;
    try out.append(ev.arena, '{');
    for (try sorted_keys(ev, t), 0..) |k, i| {
        if (i > 0) try out.append(ev.arena, ',');
        if (!try write_key(ev, out, value.as_str(&ev.o, k))) return false;
        const f = value.raw_get(&ev.o, t, k);
        if (is_object(ev, f) and !try field_list(ev, out, f.u.t, depth + 1)) return false;
    }
    try out.append(ev.arena, '}');
    return true;
}

/// write_cells: the leaf cells of object c in the depth-first order of template t.
/// Past host.TOON_DEPTH_MAX: false (the shape check stops there first).
fn cells(ev: *Eval, out: *Out, t: TableId, c: TableId, first: *bool, depth: u32) Error!bool {
    if (depth > host.TOON_DEPTH_MAX) return false;
    for (try sorted_keys(ev, t)) |k| {
        const tf = value.raw_get(&ev.o, t, k);
        const cf = value.raw_get(&ev.o, c, k);
        if (is_object(ev, tf)) {
            if (!try cells(ev, out, tf.u.t, cf.u.t, first, depth + 1)) return false;
            continue;
        }
        if (!first.*) try out.append(ev.arena, ',');
        first.* = false;
        if (!try write_value(ev, out, cf)) return false;
    }
    return true;
}

fn write_value(ev: *Eval, out: *Out, v: Value) Error!bool {
    switch (v.kind) {
        .bool => try out.appendSlice(ev.arena, if (v.u.b) "true" else "false"),
        .int => try out.print(ev.arena, "{d}", .{v.u.i}),
        .float => try write_float(ev.arena, out, v.u.f),
        .string => return write_string(ev, out, value.as_str(&ev.o, v)),
        else => try out.appendSlice(ev.arena, "null"),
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
fn quote_byte(c: u8) bool {
    return c < 0x20 or c == ':' or c == '"' or c == '\\' or c == '[' or c == ']' or c == '{' or
        c == '}' or c == ',';
}

/// write_string: a string value, quoted when §7.2 requires it; false when not valid UTF-8.
fn write_string(ev: *Eval, out: *Out, s: []const u8) Error!bool {
    var quote = false;
    var high = false;
    for (s) |c| {
        if (quote_byte(c)) quote = true;
        if (c >= 0x80) high = true;
    }
    if (high and !std.unicode.utf8ValidateSlice(s)) return false;
    if (quote or quote_needed(s)) {
        try write_quoted(ev.arena, out, s);
    } else {
        try out.appendSlice(ev.arena, s);
    }
    return true;
}

/// quote_needed: the §7.2 conditions beyond the byte classes (not at the root).
fn quote_needed(s: []const u8) bool {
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

test "the field list stops at the TOON depth limit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(arena_state.allocator(), &ev, &sink.writer);
    const t = try value.new_table(&ev.o, ev.arena, 0, .object);
    var out: Out = .empty;
    try std.testing.expect(try field_list(&ev, &out, t, host.TOON_DEPTH_MAX));
    try std.testing.expect(!try field_list(&ev, &out, t, host.TOON_DEPTH_MAX + 1));
}

test "the cells stop at the TOON depth limit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var ev: Eval = undefined;
    try test_eval(arena_state.allocator(), &ev, &sink.writer);
    const t = try value.new_table(&ev.o, ev.arena, 0, .object);
    var out: Out = .empty;
    var first = true;
    try std.testing.expect(try cells(&ev, &out, t, t, &first, host.TOON_DEPTH_MAX));
    try std.testing.expect(!try cells(&ev, &out, t, t, &first, host.TOON_DEPTH_MAX + 1));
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
    try std.testing.expectEqual(false, try write_value(&ev, &output, string));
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
