// reference: src/native_eval/structured.odin:107
const std = @import("std");
const eval = @import("../lua/eval.zig");
const value = @import("../lua/value.zig");
const regex = @import("../regex/regex.zig");
const Eval = eval.Eval;
const TableId = value.TableId;
const Value = value.Value;
const Failure = value.Error;
const nil = value.NIL;

pub const Parsed = struct { result: TableId, items: TableId };
const Args = struct {
    path: Value,
    pattern: Value,
    literal: bool,
    ignore_case: bool,
    context: i64,
};

const Separator = enum(u8) { hit = ':', context = '-' };
const Line = struct { number: []const u8, text: []const u8 };
const Location = struct { path: []const u8, line: Line };

fn digits_len(bytes: []const u8) usize {
    for (bytes, 0..) |byte, index| if (!std.ascii.isDigit(byte)) return index;
    return bytes.len;
}

fn line_at(bytes: []const u8, separator: Separator) ?Line {
    const end = digits_len(bytes);
    if (end == 0 or end == bytes.len or bytes[end] != @backingInt(separator)) return null;
    return .{ .number = bytes[0..end], .text = bytes[end + 1 ..] };
}

fn location(bytes: []const u8) ?Location {
    for (bytes, 0..) |byte, index| {
        if (byte != ':') continue;
        if (line_at(bytes[index + 1 ..], .hit)) |line| {
            return .{ .path = bytes[0..index], .line = line };
        }
    }
    return null;
}

fn put(ev: *Eval, target: TableId, key: []const u8, item: Value) Failure!void {
    try value.raw_set_str(&ev.o, ev.arena, target, key, item);
}

fn str(ev: *Eval, bytes: []const u8) Failure!Value {
    return value.str_copy(&ev.o, ev.arena, bytes);
}

fn append(ev: *Eval, list: TableId, item: Value) Failure!void {
    const index = value.int_value(value.raw_len(&ev.o, list) + 1);
    try value.raw_set(&ev.o, ev.arena, list, index, item);
}

fn table(ev: *Eval, array: bool) Failure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, if (array) .array else .object);
}

fn number(bytes: []const u8) Value {
    return value.str_to_number(bytes) orelse nil;
}

fn as_float(item: Value) f64 {
    return switch (item.kind) {
        .int => @floatFromInt(item.u.i),
        .float => item.u.f,
        else => 0,
    };
}

fn context_count(ev: *Eval, item: Value) i64 {
    return eval.to_integer_strict(&ev.o, item) orelse 0;
}

fn match_column(ev: *Eval, args: Args, text: []const u8) Failure!Value {
    var number_buffer: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const pattern = switch (args.pattern.kind) {
        .string, .int, .float => value.basic_tostring(&ev.o, &number_buffer, args.pattern),
        else => {
            if (!args.literal) return nil;
            return eval.throw(ev, try ev.arena.print(
                "bad argument #2 to 'find' (string expected, got {s})",
                .{value.type_name(args.pattern)},
            ));
        },
    };
    if (args.literal) {
        const start = if (args.ignore_case)
            std.ascii.findIgnoreCase(text, pattern)
        else
            std.mem.find(u8, text, pattern);
        return if (start) |index| value.int_value(@intCast(index + 1)) else nil;
    }
    var offsets: std.ArrayList(i64) = .empty;
    defer offsets.deinit(ev.arena);
    _ = regex.exec(
        ev.arena,
        text,
        pattern,
        if (args.ignore_case) "i" else "",
        0,
        1,
        &offsets,
        false,
        regex.INTS_MAX,
        -1,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return nil,
    };
    return if (offsets.items.len > 0) value.int_value(offsets.items[0] + 1) else nil;
}

const Match = struct { item: TableId, line: Value };

fn parse_group(
    ev: *Eval,
    args: Args,
    rows: []const []const u8,
    single: bool,
    items: TableId,
) Failure!void {
    var matches: std.ArrayList(Match) = .empty;
    var path = args.path;
    for (rows) |row| {
        const line = if (single)
            line_at(row, .hit) orelse continue
        else blk: {
            const hit = location(row) orelse continue;
            path = try str(ev, hit.path);
            break :blk hit.line;
        };
        const item = try table(ev, false);
        const line_number = number(line.number);
        try put(ev, item, "line", line_number);
        try put(ev, item, "path", path);
        try put(ev, item, "text", try str(ev, line.text));
        try put(ev, item, "col", try match_column(ev, args, line.text));
        try append(ev, items, value.table_value(item));
        try matches.append(ev.arena, .{ .item = item, .line = line_number });
    }
    if (matches.items.len == 0) return;
    const prefix = if (single) "" else try ev.arena.print("{s}-", .{value.as_str(&ev.o, path)});
    var next: usize = 0;
    for (rows) |row| {
        if (!std.mem.startsWith(u8, row, prefix)) continue;
        const line = line_at(row[prefix.len..], .context) orelse continue;
        const line_number = number(line.number);
        const position = as_float(line_number);
        while (next < matches.items.len and as_float(matches.items[next].line) < position) {
            next += 1;
        }
        const reach: f64 = @floatFromInt(args.context);
        const after = next > 0 and (next == matches.items.len or
            position <= as_float(matches.items[next - 1].line) + reach);
        const target = matches.items[if (after) next - 1 else next].item;
        const field = if (after) "after" else "before";
        const old = value.raw_get_str(&ev.o, target, field);
        const context = if (old.kind == .table) old.u.t else blk: {
            const list = try table(ev, true);
            try put(ev, target, field, value.table_value(list));
            break :blk list;
        };
        const item = try table(ev, false);
        try put(ev, item, "line", line_number);
        try put(ev, item, "text", try str(ev, line.text));
        try append(ev, context, value.table_value(item));
    }
}

/// Parse the listed lines, not the details for the wire observer.
pub fn parse(ev: *Eval, fields: TableId, text: []const u8) Failure!Parsed {
    const args: Args = .{
        .path = value.raw_get_str(&ev.o, fields, "path"),
        .pattern = value.raw_get_str(&ev.o, fields, "pattern"),
        .literal = value.truthy(value.raw_get_str(&ev.o, fields, "literal")),
        .ignore_case = value.truthy(value.raw_get_str(&ev.o, fields, "ignoreCase")),
        .context = context_count(ev, value.raw_get_str(&ev.o, fields, "context")),
    };
    var rows: std.ArrayList([]const u8) = .empty;
    var truncated = false;
    var total = nil;
    var single = true;
    // Each iteration consumes at least one byte of the bounded job result.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 and lines.index == null) break;
        const row = if (lines.index != null and std.mem.endsWith(u8, raw, "\r"))
            raw[0 .. raw.len - 1]
        else
            raw;
        if (std.mem.startsWith(u8, row, "[")) {
            if (std.mem.find(u8, row, " more lines") == null) continue;
            truncated = true;
            if (std.mem.cut(u8, row, " of ")) |parts| {
                const digits = parts[1][0..digits_len(parts[1])];
                const count = std.fmt.parseInt(i64, digits, 10) catch {
                    total = nil;
                    continue;
                };
                total = value.int_value(count);
            }
            continue;
        }
        if (std.mem.eql(u8, row, "No matches")) continue;
        if (!std.mem.eql(u8, row, "--") and line_at(row, .hit) == null and
            line_at(row, .context) == null) single = false;
        try rows.append(ev.arena, row);
    }
    const items = try table(ev, true);
    var first: usize = 0;
    for (rows.items, 0..) |row, index| {
        if (!std.mem.eql(u8, row, "--")) continue;
        try parse_group(ev, args, rows.items[first..index], single, items);
        first = index + 1;
    }
    try parse_group(ev, args, rows.items[first..], single, items);
    const result = try table(ev, false);
    try put(ev, result, "items", value.table_value(items));
    try put(ev, result, "rows", value.table_value(items));
    try put(ev, result, "truncated", value.bool_value(truncated));
    try put(ev, result, "total", total);
    if (!truncated) try put(ev, result, "paths", value.table_value(try unique_paths(ev, items)));
    return .{ .result = result, .items = items };
}

fn unique_paths(ev: *Eval, items: TableId) Failure!TableId {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const paths = try table(ev, true);
    const count = value.raw_len(&ev.o, items);
    var index: i64 = 1;
    while (index <= count) : (index += 1) {
        const item = value.raw_get(&ev.o, items, value.int_value(index));
        const path = value.raw_get_str(&ev.o, item.u.t, "path");
        if (path.kind != .string) continue;
        const entry = try seen.getOrPut(ev.arena, value.as_str(&ev.o, path));
        if (!entry.found_existing) try append(ev, paths, path);
    }
    return paths;
}

test {
    _ = @import("unified_grep.zig");
    _ = @import("unified_read.zig");
}
