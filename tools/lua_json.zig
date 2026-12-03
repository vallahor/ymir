//! The JSON of the script library for the tool programs in tools/: json.encode writes object keys
//! in byte order, a whole float with ".0", and json.decode reads a line or gives nothing.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");
const Value = std.json.Value;

/// The deepest value that `encode` writes.
pub const ENCODE_DEPTH_MAX = 128;

pub const EncodeError = error{ OutOfMemory, TooDeep };

/// A JSON float as json.encode writes it: the shortest digits, scientific when |f| < 1e-6 or
/// >= 1e21 (an exponent of at least two digits with its sign), ".0" on a whole number.
pub fn json_float(w: *Io.Writer, f: f64) Io.Writer.Error!void {
    const a = @abs(f);
    if (a != 0 and (a < 1e-6 or a >= 1e21)) {
        var buffer: [64]u8 = undefined;
        const sci = std.mem.print(&buffer, "{e}", .{f}) catch unreachable;
        const e_at = std.mem.findScalar(u8, sci, 'e').?;
        const exp = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
        const sign: u8 = if (exp < 0) '-' else '+';
        return w.print("{s}e{c}{d:0>2}", .{ sci[0..e_at], sign, @abs(exp) });
    }
    var buffer: [400]u8 = undefined;
    const fixed = std.mem.print(&buffer, "{d}", .{f}) catch unreachable;
    try w.writeAll(fixed);
    if (std.mem.findAny(u8, fixed, ".e") == null) try w.writeAll(".0");
}

/// json.encode of a decoded value: object keys in byte order.
pub fn encode(arena: std.mem.Allocator, value: Value) EncodeError![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    encode_value(arena, &out.writer, value, 0) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory, error.TooDeep => |e| return e,
    };
    return out.written();
}

fn encode_value(
    arena: std.mem.Allocator,
    w: *Io.Writer,
    value: Value,
    depth: u32,
) (Io.Writer.Error || EncodeError)!void {
    if (depth >= ENCODE_DEPTH_MAX) return error.TooDeep;
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try json_float(w, f),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try w.print("{f}", .{std.json.fmt(s, .{})}),
        .array => |items| {
            try w.writeByte('[');
            for (items.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try encode_value(arena, w, item, depth + 1);
            }
            try w.writeByte(']');
        },
        .object => |object| {
            const keys = try arena.dupe([]const u8, object.keys());
            std.mem.sort([]const u8, keys, {}, common.less);
            try w.writeByte('{');
            for (keys, 0..) |key, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{f}:", .{std.json.fmt(key, .{})});
                try encode_value(arena, w, object.get(key).?, depth + 1);
            }
            try w.writeByte('}');
        },
    }
}

/// A line as json.decode reads it, or null when it is not JSON.
pub fn decode(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?Value {
    return std.json.parseFromSliceLeaky(Value, arena, line, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}
