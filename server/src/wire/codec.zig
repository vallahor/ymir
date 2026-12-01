//! The wire codec: Zig values to compact JSON and back, generated from the types at compile time.
//!
//! Encoding writes struct members in declaration order, so the byte order of members is fixed.
//! Enums go out as their tag names (a tag such as `@"turn.started"` is its wire name). A null
//! optional member is left out, and so is a zero member that the struct names in its
//! `omit_empty` declaration (`pub const omit_empty = .{"items"};`). A `Raw` goes out as its
//! bytes, which forwards JSON without encoding it again.
//!
//! Decoding reads one JSON value into a type. Unknown members are skipped; a repeated member
//! keeps its last value. A missing required member, a wrong JSON kind or an unknown enum name
//! fails, and the `Diagnostic` names the member path (as `input.images[0].base64`). A null
//! optional or `omit_empty` member counts as absent. Decoded strings without escapes and `Raw`
//! values are views of the text; other strings and slices live in the arena, so one arena per
//! message frees a decoded value at once.

const std = @import("std");
const assert = std.debug.assert;
const scan = @import("scan.zig");

/// JSON text that is written as it is and decoded as the bytes that came. An empty `Raw` is
/// the zero value: `omit_empty` leaves it out, else it goes out as `null`.
pub const Raw = struct {
    json: []const u8 = "",
};

pub const EncodeError = std.Io.Writer.Error || error{ TooDeep, NonFiniteFloat };

/// Writes `value` as compact JSON.
pub fn encode(
    w: *std.Io.Writer,
    // TODO: Callers pass open sets of JSON types. Add a typed entry point and migrate callers.
    value: anytype,
) EncodeError!void {
    return encode_depth(w, @TypeOf(value), value, 0);
}

fn encode_depth(w: *std.Io.Writer, comptime T: type, value: T, depth: u32) EncodeError!void {
    if (depth >= scan.DEPTH_MAX) return error.TooDeep;
    if (T == Raw) {
        try w.writeAll(if (value.json.len == 0) "null" else value.json);
        return;
    }
    switch (@typeInfo(T)) {
        .bool => try w.writeAll(if (value) "true" else "false"),
        .int, .comptime_int => try w.print("{d}", .{value}),
        .float => try write_float(w, value),
        .comptime_float => try write_float(w, @as(f64, value)),
        .optional => |optional| if (value) |inner| {
            try encode_depth(w, optional.child, inner, depth);
        } else {
            try w.writeAll("null");
        },
        .@"enum" => try write_string(w, @tagName(value)),
        .pointer => |pointer| switch (pointer.size) {
            .slice => if (pointer.child == u8) {
                try write_string(w, value);
            } else {
                try encode_slice(w, T, value, depth);
            },
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| if (array.child == u8) {
                    try write_string(w, value);
                } else {
                    const items = value[0..];
                    try encode_slice(w, @TypeOf(items), items, depth);
                },
                else => try encode_depth(w, pointer.child, value.*, depth),
            },
            else => @compileError("the codec has no JSON form for " ++ @typeName(T)),
        },
        .array => {
            const items = value[0..];
            try encode_slice(w, @TypeOf(items), items, depth);
        },
        .@"struct" => try encode_struct(w, T, value, depth),
        else => @compileError("the codec has no JSON form for " ++ @typeName(T)),
    }
}

fn encode_slice(
    w: *std.Io.Writer,
    comptime Items: type,
    items: Items,
    depth: u32,
) EncodeError!void {
    try w.writeByte('[');
    for (items, 0..) |item, index| {
        if (index > 0) try w.writeByte(',');
        try encode_depth(w, @TypeOf(item), item, depth + 1);
    }
    try w.writeByte(']');
}

fn encode_struct(w: *std.Io.Writer, comptime T: type, value: T, depth: u32) EncodeError!void {
    @setEvalBranchQuota(@typeInfo(T).@"struct".field_names.len * 128 + 1000);
    comptime check_omit_empty(T);
    const info = @typeInfo(T).@"struct";
    try w.writeByte('{');
    var first = true;
    inline for (info.field_names) |name| {
        const field = @field(value, name);
        if (!skip_member(T, name, field)) {
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll(comptime member_key(name));
            try encode_depth(w, @FieldType(T, name), field, depth + 1);
        }
    }
    try w.writeByte('}');
}

fn skip_member(comptime T: type, comptime name: []const u8, field: @FieldType(T, name)) bool {
    const Field = @FieldType(T, name);
    if (comptime @typeInfo(Field) == .optional) {
        if (field == null) return true;
    }
    if (comptime omits_empty(T, name)) return is_zero(Field, field);
    return false;
}

/// `"name":`, made at compile time. A field name never needs escapes.
fn member_key(comptime name: []const u8) []const u8 {
    for (name) |c| {
        if (c < 0x20 or c == '"' or c == '\\')
            @compileError("a member name needs escapes: " ++ name);
    }
    return "\"" ++ name ++ "\":";
}

fn omits_empty(comptime T: type, comptime name: []const u8) bool {
    if (!@hasDecl(T, "omit_empty")) return false;
    for (T.omit_empty) |omitted| {
        if (std.mem.eql(u8, omitted, name)) return true;
    }
    return false;
}

fn check_omit_empty(comptime T: type) void {
    if (!@hasDecl(T, "omit_empty")) return;
    for (T.omit_empty) |omitted| {
        if (!@hasField(T, omitted)) {
            @compileError(@typeName(T) ++ ".omit_empty names no field: " ++ omitted);
        }
    }
}

/// The zero value of a member: false, 0, an empty string, slice or `Raw`, the first enum tag,
/// null, or a struct whose members are all zero.
fn is_zero(comptime T: type, value: T) bool {
    if (T == Raw) return value.json.len == 0;
    switch (@typeInfo(T)) {
        .bool => return !value,
        .int, .float => return value == 0,
        .optional => return value == null,
        .@"enum" => return @backingInt(value) == 0,
        .pointer => |pointer| {
            if (pointer.size != .slice)
                @compileError("omit_empty needs a slice, not " ++ @typeName(T));
            return value.len == 0;
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!is_zero(@FieldType(T, name), @field(value, name))) return false;
            }
            return true;
        },
        else => @compileError("omit_empty has no zero value for " ++ @typeName(T)),
    }
}

/// Writes a JSON string. Quote, backslash and control characters are escaped, U+2028 and
/// U+2029 too (JavaScript line ends), and each byte that is not part of valid UTF-8 becomes
/// U+FFFD. The output never holds a raw line end, so a message stays on one line.
pub fn write_string(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    try write_string_inner(w, text);
    try w.writeByte('"');
}

/// Writes the escaped bytes of a JSON string without its quotes, so one string can be written
/// from several parts.
pub fn write_string_inner(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    return quote_inner(true, w, text);
}

fn plain_end(comptime vector: bool, bytes: []const u8) usize {
    const bytes_max = bytes.len;
    const lanes = 16;
    const Bytes = @Vector(lanes, u8);
    var index: usize = 0;
    if (vector) {
        while (bytes_max - index >= lanes) : (index += lanes) {
            const block: Bytes = bytes[index..][0..lanes].*;
            const control: u16 = @bitCast(block < @as(Bytes, @splat(0x20)));
            const high: u16 = @bitCast(block >= @as(Bytes, @splat(0x80)));
            const quote: u16 = @bitCast(block == @as(Bytes, @splat('"')));
            const slash: u16 = @bitCast(block == @as(Bytes, @splat('\\')));
            const special = control | high | quote | slash;
            const mask: @Vector(lanes, bool) = @bitCast(special);
            if (std.simd.firstTrue(mask)) |at| return index + at;
        }
    }
    while (index < bytes_max) : (index += 1) {
        const c = bytes[index];
        if (c < 0x20 or c >= 0x80 or c == '"' or c == '\\') break;
    }
    return index;
}

fn quote_inner(
    comptime vector: bool,
    w: *std.Io.Writer,
    text: []const u8,
) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    var start: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        index += plain_end(vector, text[index..]);
        if (index == text.len) break;
        const c = text[index];
        var width: usize = 1;
        var code_point: u21 = c;
        if (c >= 0x80) {
            code_point = decode_utf8(text[index..], &width);
            if (code_point != 0xfffd and code_point != 0x2028 and code_point != 0x2029) {
                index += width;
                continue;
            }
            // A U+FFFD that came as valid bytes stays as it is.
            if (code_point == 0xfffd and width == 3) {
                index += width;
                continue;
            }
        }
        try w.writeAll(text[start..index]);
        switch (code_point) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                const escaped = [6]u8{
                    '\\',                          'u',
                    hex[(code_point >> 12) & 0xf], hex[(code_point >> 8) & 0xf],
                    hex[(code_point >> 4) & 0xf],  hex[code_point & 0xf],
                };
                try w.writeAll(&escaped);
            },
        }
        index += width;
        start = index;
    }
    try w.writeAll(text[start..]);
}

/// The code point at the start of `bytes` (its first byte is 0x80 or more) and its width.
/// Bytes that are not valid UTF-8 give U+FFFD with width 1.
fn decode_utf8(bytes: []const u8, width: *usize) u21 {
    assert(bytes.len > 0);
    width.* = 1;
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 0xfffd;
    if (length > bytes.len) return 0xfffd;
    const code_point = std.unicode.utf8Decode(bytes[0..length]) catch return 0xfffd;
    width.* = length;
    return code_point;
}

/// Writes a finite number in the shortest form that reads back to the same value: plain
/// decimals when the decimal exponent is from -4 to 5, else `d.ddde+XX`. This is the `%g`
/// form with the shortest precision of C and Go (`strconv.FormatFloat(f, 'g', -1, 64)`), so
/// the bytes match other JSON writers that use it.
pub fn write_float(w: *std.Io.Writer, value: f64) EncodeError!void {
    if (!std.math.isFinite(value)) return error.NonFiniteFloat;
    var buffer: [64]u8 = undefined;
    // `{e}` gives the shortest round-trip digits, as `d.ddde±N`.
    const scientific = std.mem.print(&buffer, "{e}", .{value}) catch unreachable;
    var digits: [32]u8 = undefined;
    var digit_count: usize = 0;
    var index: usize = 0;
    const negative = scientific[0] == '-';
    if (negative) index = 1;
    while (scientific[index] != 'e') : (index += 1) {
        if (scientific[index] != '.') {
            digits[digit_count] = scientific[index];
            digit_count += 1;
        }
    }
    const exponent = std.fmt.parseInt(i32, scientific[index + 1 ..], 10) catch unreachable;
    if (negative) try w.writeByte('-');
    if (digit_count == 1 and digits[0] == '0') {
        try w.writeByte('0');
        return;
    }
    if (exponent < -4 or exponent >= 6) {
        try w.writeByte(digits[0]);
        if (digit_count > 1) {
            try w.writeByte('.');
            try w.writeAll(digits[1..digit_count]);
        }
        const magnitude: u32 = @abs(exponent);
        try w.writeAll(if (exponent < 0) "e-" else "e+");
        if (magnitude < 10) try w.writeByte('0');
        try w.print("{d}", .{magnitude});
        return;
    }
    // Plain decimals: `point` digits before the decimal point.
    const point: i32 = exponent + 1;
    const count: i32 = @intCast(digit_count);
    if (point <= 0) {
        try w.writeAll("0.");
        try w.splatByteAll('0', @intCast(-point));
        try w.writeAll(digits[0..digit_count]);
        return;
    }
    if (point >= count) {
        try w.writeAll(digits[0..digit_count]);
        try w.splatByteAll('0', @intCast(point - count));
        return;
    }
    const split: usize = @intCast(point);
    try w.writeAll(digits[0..split]);
    try w.writeByte('.');
    try w.writeAll(digits[split..digit_count]);
}

/// JSON text written again with the keys of each object sorted by their bytes, so an
/// encoding is stable whatever order the producer wrote. Text that does not parse stays as
/// it came, and so does a value nested deeper than `scan.DEPTH_MAX`.
pub fn sorted_json(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return text,
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    write_sorted(arena, &out.writer, value, 0) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep, error.NonFiniteFloat => return text,
    };
    return out.written();
}

fn write_sorted(
    arena: std.mem.Allocator,
    w: *std.Io.Writer,
    value: std.json.Value,
    depth: u32,
) (EncodeError || std.mem.Allocator.Error)!void {
    if (depth >= scan.DEPTH_MAX) return error.TooDeep;
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |flag| try w.writeAll(if (flag) "true" else "false"),
        .integer => |number| try w.print("{d}", .{number}),
        .float => |number| try write_float(w, number),
        .number_string => |number| try w.writeAll(number),
        .string => |text| try write_string(w, text),
        .array => |list| {
            try w.writeByte('[');
            for (list.items, 0..) |item, index| {
                if (index > 0) try w.writeByte(',');
                try write_sorted(arena, w, item, depth + 1);
            }
            try w.writeByte(']');
        },
        .object => |map| {
            const keys = try arena.dupe([]const u8, map.keys());
            std.mem.sort([]const u8, keys, {}, key_less);
            try w.writeByte('{');
            for (keys, 0..) |key, index| {
                if (index > 0) try w.writeByte(',');
                try write_string(w, key);
                try w.writeByte(':');
                try write_sorted(arena, w, map.get(key).?, depth + 1);
            }
            try w.writeByte('}');
        },
    }
}

fn key_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// Decoding

pub const DecodeError = error{
    SyntaxError,
    TooDeep,
    MissingMember,
    WrongKind,
    UnknownName,
    OutOfRange,
    TrailingData,
    OutOfMemory,
};

/// The most bytes of a member path that a `Diagnostic` keeps.
pub const PATH_BYTES_MAX: u32 = 256;

/// What failed in a decode: the reason, the byte offset and the member path.
pub const Diagnostic = struct {
    reason: []const u8 = "",
    offset: u32 = 0,
    path_buffer: [PATH_BYTES_MAX]u8 = undefined,
    path_len: u32 = 0,

    pub fn path(diagnostic: *const Diagnostic) []const u8 {
        return diagnostic.path_buffer[0..diagnostic.path_len];
    }
};

const PathElement = union(enum) {
    name: []const u8,
    index: u32,
};

/// The most bytes of an escaped member name that decoding matches against field names. A
/// longer escaped name matches no field, because no field name is that long.
const KEY_BYTES_MAX: u32 = 256;

/// Reads `text` (one JSON value with optional whitespace around it) into a `T`.
pub fn decode(
    comptime T: type,
    arena: std.mem.Allocator,
    text: []const u8,
    diagnostic: ?*Diagnostic,
) DecodeError!T {
    var decoder: Decoder = .{ .text = text, .arena = arena, .diagnostic = diagnostic };
    const value = try decoder.read(T);
    decoder.position = scan.skip_whitespace(text, decoder.position);
    if (decoder.position != text.len)
        return decoder.fail(error.TrailingData, "text after the value");
    return value;
}

const Decoder = struct {
    text: []const u8,
    position: usize = 0,
    arena: std.mem.Allocator,
    diagnostic: ?*Diagnostic,
    depth: u32 = 0,
    path: [scan.DEPTH_MAX + 1]PathElement = undefined,
    path_count: u32 = 0,

    fn fail(decoder: *Decoder, err: DecodeError, reason: []const u8) DecodeError {
        const diagnostic = decoder.diagnostic orelse return err;
        if (diagnostic.reason.len > 0) return err;
        diagnostic.reason = reason;
        diagnostic.offset = @intCast(@min(decoder.position, std.math.maxInt(u32)));
        var out: std.Io.Writer = .fixed(&diagnostic.path_buffer);
        for (decoder.path[0..decoder.path_count], 0..) |element, index| {
            switch (element) {
                .name => |name| {
                    if (index > 0) out.writeByte('.') catch break;
                    out.writeAll(name) catch break;
                },
                .index => |item| out.print("[{d}]", .{item}) catch break,
            }
        }
        diagnostic.path_len = @intCast(out.buffered().len);
        return err;
    }

    fn push_path(decoder: *Decoder, element: PathElement) void {
        assert(decoder.path_count < decoder.path.len);
        decoder.path[decoder.path_count] = element;
        decoder.path_count += 1;
    }

    fn pop_path(decoder: *Decoder) void {
        assert(decoder.path_count > 0);
        decoder.path_count -= 1;
    }

    fn enter(decoder: *Decoder) DecodeError!void {
        if (decoder.depth >= scan.DEPTH_MAX) return decoder.fail(error.TooDeep, "nested too deep");
        decoder.depth += 1;
    }

    fn current(decoder: *Decoder) DecodeError!u8 {
        decoder.position = scan.skip_whitespace(decoder.text, decoder.position);
        if (decoder.position >= decoder.text.len) {
            return decoder.fail(error.SyntaxError, "the text ends early");
        }
        return decoder.text[decoder.position];
    }

    fn read(decoder: *Decoder, comptime T: type) DecodeError!T {
        const first = try decoder.current();
        if (T == Raw) {
            const start = decoder.position;
            const end = scan.value_end(decoder.text, start) catch |err| {
                return decoder.fail(err, "not valid JSON");
            };
            decoder.position = end;
            return .{ .json = decoder.text[start..end] };
        }
        switch (@typeInfo(T)) {
            .optional => |optional| {
                if (first == 'n') {
                    try decoder.literal("null");
                    return null;
                }
                return try decoder.read(optional.child);
            },
            .bool => {
                if (first == 't') {
                    try decoder.literal("true");
                    return true;
                }
                if (first == 'f') {
                    try decoder.literal("false");
                    return false;
                }
                return decoder.fail(error.WrongKind, "expected a boolean");
            },
            .int => return decoder.integer(T),
            .float => {
                const token = try decoder.number();
                return std.fmt.parseFloat(
                    T,
                    token,
                ) catch decoder.fail(error.OutOfRange, "bad number");
            },
            .@"enum" => {
                const name = try decoder.string();
                return std.meta.stringToEnum(
                    T,
                    name,
                ) orelse decoder.fail(error.UnknownName, "unknown name");
            },
            .pointer => |pointer| {
                if (pointer.size != .slice)
                    @compileError("decode needs a slice, not " ++ @typeName(T));
                if (pointer.child == u8) return decoder.string();
                return decoder.array(pointer.child);
            },
            .array => |fixed| {
                const items = try decoder.array(fixed.child);
                if (items.len != fixed.len) {
                    return decoder.fail(error.WrongKind, "wrong array length");
                }
                return items[0..fixed.len].*;
            },
            .@"struct" => return decoder.object(T),
            else => @compileError("the codec has no JSON form for " ++ @typeName(T)),
        }
    }

    fn literal(decoder: *Decoder, word: []const u8) DecodeError!void {
        decoder.position = scan.literal_end(decoder.text, decoder.position, word) catch |err| {
            return decoder.fail(err, "bad literal");
        };
    }

    fn number(decoder: *Decoder) DecodeError![]const u8 {
        const first = try decoder.current();
        if (scan.kind_of(first) != .number)
            return decoder.fail(error.WrongKind, "expected a number");
        const start = decoder.position;
        decoder.position = scan.number_end(decoder.text, start) catch |err| {
            return decoder.fail(err, "bad number");
        };
        return decoder.text[start..decoder.position];
    }

    fn integer(decoder: *Decoder, comptime T: type) DecodeError!T {
        const token = try decoder.number();
        if (std.mem.findAny(u8, token, ".eE") == null) {
            return std.fmt.parseInt(
                T,
                token,
                10,
            ) catch decoder.fail(error.OutOfRange, "integer out of range");
        }
        // A number with a fraction or an exponent is an integer when its value is whole. Only
        // values that f64 holds exactly (up to 2^53) are taken.
        const float = std.fmt.parseFloat(f64, token) catch unreachable;
        if (float != @trunc(float)) return decoder.fail(error.WrongKind, "expected an integer");
        if (@abs(float) > 9007199254740992.0)
            return decoder.fail(error.OutOfRange, "integer out of range");
        const whole: i64 = @intFromFloat(float);
        return std.math.cast(
            T,
            whole,
        ) orelse decoder.fail(error.OutOfRange, "integer out of range");
    }

    fn string(decoder: *Decoder) DecodeError![]const u8 {
        const first = try decoder.current();
        if (first != '"') return decoder.fail(error.WrongKind, "expected a string");
        const start = decoder.position;
        const token = scan.string_end(decoder.text, start) catch |err| {
            return decoder.fail(err, "bad string");
        };
        decoder.position = token.end;
        const inner = decoder.text[start + 1 .. token.end - 1];
        if (!token.escaped) return inner;
        const out = try decoder.arena.alloc(u8, inner.len);
        return out[0..scan.unescape(inner, out)];
    }

    fn array(decoder: *Decoder, comptime Child: type) DecodeError![]const Child {
        const first = try decoder.current();
        if (first != '[') return decoder.fail(error.WrongKind, "expected an array");
        try decoder.enter();
        decoder.position += 1;
        var items: std.ArrayList(Child) = .empty;
        if (try decoder.current() == ']') {
            decoder.position += 1;
            decoder.depth -= 1;
            return &.{};
        }
        // Each element takes at least one byte, so the text length bounds the loop.
        var index: u32 = 0;
        while (index <= decoder.text.len) : (index += 1) {
            decoder.push_path(.{ .index = index });
            try items.append(decoder.arena, try decoder.read(Child));
            decoder.pop_path();
            const next = try decoder.current();
            decoder.position += 1;
            if (next == ']') break;
            if (next != ',') return decoder.fail(error.SyntaxError, "expected , or ]");
        }
        decoder.depth -= 1;
        return items.items;
    }

    fn object(decoder: *Decoder, comptime T: type) DecodeError!T {
        comptime check_omit_empty(T);
        const Member = std.meta.FieldEnum(T);
        const names = @typeInfo(T).@"struct".field_names;
        const types = @typeInfo(T).@"struct".field_types;
        const first = try decoder.current();
        if (first != '{') return decoder.fail(error.WrongKind, "expected an object");
        try decoder.enter();
        decoder.position += 1;
        var result: T = undefined;
        var seen: [names.len]bool = @splat(false);
        var empty = try decoder.current() == '}';
        if (empty) decoder.position += 1;
        // Each member takes at least one byte, so the text length bounds the loop.
        var count: usize = 0;
        while (!empty and count <= decoder.text.len) : (count += 1) {
            var key_buffer: [KEY_BYTES_MAX]u8 = undefined;
            const member = std.meta.stringToEnum(Member, try decoder.key(&key_buffer));
            if (member) |known| {
                switch (known) {
                    inline else => |field| {
                        const name = @tagName(field);
                        const Field = @FieldType(T, name);
                        const field_index = @backingInt(field);
                        decoder.push_path(.{ .name = name });
                        const optional = comptime @typeInfo(Field) == .optional or
                            omits_empty(T, name);
                        if (optional and try decoder.current() == 'n') {
                            try decoder.literal("null");
                            seen[field_index] = false;
                        } else {
                            @field(result, name) = try decoder.read(Field);
                            seen[field_index] = true;
                        }
                        decoder.pop_path();
                    },
                }
            } else {
                _ = try decoder.read(Raw);
            }
            const next = try decoder.current();
            decoder.position += 1;
            if (next == '}') empty = true else if (next != ',') {
                return decoder.fail(error.SyntaxError, "expected , or }");
            }
        }
        @setEvalBranchQuota(names.len * 128 + 1000);
        inline for (names, types, @typeInfo(
            T,
        ).@"struct".field_attrs, 0..) |name, Field, attrs, field_index| {
            if (!seen[field_index]) {
                if (comptime @typeInfo(Field) == .optional) {
                    @field(result, name) = null;
                } else if (comptime attrs.defaultValue(Field)) |default| {
                    @field(result, name) = default;
                } else if (comptime omits_empty(T, name)) {
                    @field(result, name) = std.mem.zeroes(Field);
                } else {
                    decoder.push_path(.{ .name = name });
                    return decoder.fail(error.MissingMember, "missing");
                }
            }
        }
        decoder.depth -= 1;
        return result;
    }

    /// Reads `"name":` and returns the name. An escaped name is unescaped into `buffer`; one
    /// longer than the buffer comes back as an empty name, which matches no field.
    fn key(decoder: *Decoder, buffer: *[KEY_BYTES_MAX]u8) DecodeError![]const u8 {
        const first = try decoder.current();
        if (first != '"') return decoder.fail(error.SyntaxError, "expected a member name");
        const start = decoder.position;
        const token = scan.string_end(decoder.text, start) catch |err| {
            return decoder.fail(err, "bad member name");
        };
        decoder.position = token.end;
        if (try decoder.current() != ':') return decoder.fail(error.SyntaxError, "expected :");
        decoder.position += 1;
        const inner = decoder.text[start + 1 .. token.end - 1];
        if (!token.escaped) return inner;
        if (inner.len > buffer.len) return "";
        return buffer[0..scan.unescape(inner, buffer[0..inner.len])];
    }
};

const testing = std.testing;

fn expect_encoded(
    expected: []const u8,
    // TODO: Tests mix inferred literals and structs. Split by kind or pass the types explicitly.
    value: anytype,
) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try encode(&out.writer, value);
    try testing.expectEqualStrings(expected, out.written());
}

// reference: src/api/codec_test.odin:177
test "codec: json.Value objects are written with sorted keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sorted = try sorted_json(arena, "{\"b\":1,\"a\":true}");
    try testing.expectEqualStrings("{\"a\":true,\"b\":1}", sorted);
    try testing.expectEqualStrings("{", try sorted_json(arena, "{"));
}

test "codec: member order, optionals and omit_empty" {
    const Kind = enum { user_message, @"x-ymir/custom" };
    const Inner = struct { a: i64, b: bool };
    const Value = struct {
        z: []const u8,
        a: ?i64 = null,
        kind: Kind,
        list: []const []const u8,
        inner: Inner,
        raw: Raw,
        empty: []const i64 = &.{},
        @"x-ymir/flag": bool = false,
        pub const omit_empty = .{ "empty", "x-ymir/flag", "raw" };
    };
    try expect_encoded(
        \\{"z":"q","kind":"x-ymir/custom","list":["a","b"],"inner":{"a":-3,"b":true}}
    , Value{
        .z = "q",
        .kind = .@"x-ymir/custom",
        .list = &.{ "a", "b" },
        .inner = .{ .a = -3, .b = true },
        .raw = .{},
    });
    try expect_encoded(
        \\{"z":"","a":0,"kind":"user_message","list":[],"inner":{"a":0,"b":false},"raw":{"k":[1]},"empty":[1],"x-ymir/flag":true}
    , Value{
        .z = "",
        .a = 0,
        .kind = .user_message,
        .list = &.{},
        .inner = .{ .a = 0, .b = false },
        .raw = .{ .json = "{\"k\":[1]}" },
        .empty = &.{1},
        .@"x-ymir/flag" = true,
    });
}

test "codec: strings" {
    try expect_encoded("\"a\\\"b\\\\c\\n\\r\\t\\u0001\\u001f\x7f\"", "a\"b\\c\n\r\t\x01\x1f\x7f");
    try expect_encoded("\"é😀\\u2028\\u2029\"", "é😀\u{2028}\u{2029}");
    try expect_encoded("\"\\ufffdx\\ufffd\\ufffd\"", "\xffx\xe2\x82");
    try expect_encoded("\"\u{fffd}\"", "\u{fffd}");
    // A surrogate written as UTF-8 bytes is not valid UTF-8.
    try expect_encoded("\"\\ufffd\\ufffd\\ufffd\"", "\xed\xa0\x80");
    try expect_encoded(
        "\"a\\\"\\\\\\n\\r\\t\\u0001\\u2028\\u2029é\"",
        "a\"\\\n\r\t\x01\u{2028}\u{2029}é",
    );
    try expect_encoded("\"x\\ufffdy\"", "x\xffy");
    // Every control byte is escaped; backspace and form feed take the \u form.
    try expect_encoded("\"\\u0000\\u0008\\u000c\\u001b\"", "\x00\x08\x0c\x1b");
}

test "codec: floats use the shortest %g form" {
    const cases = [_]struct { value: f64, text: []const u8 }{
        .{ .value = 0, .text = "0" },
        .{ .value = -0.0, .text = "-0" },
        .{ .value = 1.5, .text = "1.5" },
        .{ .value = 123, .text = "123" },
        .{ .value = 200000, .text = "200000" },
        .{ .value = 1234567, .text = "1.234567e+06" },
        .{ .value = 1e21, .text = "1e+21" },
        .{ .value = 0.0001, .text = "0.0001" },
        .{ .value = 0.00012, .text = "0.00012" },
        .{ .value = 1e-7, .text = "1e-07" },
        .{ .value = 0.1, .text = "0.1" },
        .{ .value = -2.5, .text = "-2.5" },
        .{ .value = 1e100, .text = "1e+100" },
        .{ .value = 0.0123456, .text = "0.0123456" },
    };
    for (cases) |case| try expect_encoded(case.text, case.value);
    var buffer: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.NonFiniteFloat, write_float(&out, std.math.nan(f64)));
    try testing.expectError(error.NonFiniteFloat, write_float(&out, std.math.inf(f64)));
}

test "codec: decode" {
    const Mode = enum { steer, queue };
    const Input = struct { text: []const u8, images: []const []const u8 = &.{} };
    const Params = struct {
        session: []const u8,
        input: Input,
        mode: ?Mode,
        count: u8,
        ratio: f64,
        tags: []const []const u8,
        extra: Raw,
        flag: bool,
        pub const omit_empty = .{ "tags", "extra", "flag" };
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\ {"unknown":{"a":[1,{"b":2}]},"session":"s\u00e9","input":{"text":"hi"},"count":2.0,
        \\  "ratio":1,"tags":null,"extra":{"x": [1, 2]},"session":"s2","mode":"queue"}
    ;
    const params = try decode(Params, arena, text, null);
    try testing.expectEqualStrings("s2", params.session);
    try testing.expectEqualStrings("hi", params.input.text);
    try testing.expectEqual(@as(usize, 0), params.input.images.len);
    try testing.expectEqual(Mode.queue, params.mode.?);
    try testing.expectEqual(@as(u8, 2), params.count);
    try testing.expectEqual(@as(f64, 1), params.ratio);
    try testing.expectEqual(@as(usize, 0), params.tags.len);
    try testing.expectEqualStrings("{\"x\": [1, 2]}", params.extra.json);
    try testing.expect(!params.flag);

    const failures = [_]struct { text: []const u8, err: DecodeError, path: []const u8 }{
        .{
            .text = "{\"input\":{\"text\":\"a\"},\"count\":1,\"ratio\":1,\"mode\":null}",
            .err = error.MissingMember,
            .path = "session",
        },
        .{
            .text = "{\"session\":\"a\",\"input\":{\"text\":1}}",
            .err = error.WrongKind,
            .path = "input.text",
        },
        .{
            .text = "{\"session\":\"a\",\"input\":{\"text\":\"\",\"images\":[\"x\",2]}}",
            .err = error.WrongKind,
            .path = "input.images[1]",
        },
        .{
            .text = "{\"session\":\"a\",\"input\":{\"text\":\"\"},\"mode\":\"x\"}",
            .err = error.UnknownName,
            .path = "mode",
        },
        .{
            .text = "{\"session\":\"a\",\"input\":{\"text\":\"\"},\"mode\":null,\"count\":256}",
            .err = error.OutOfRange,
            .path = "count",
        },
        .{
            .text = "{\"session\":\"a\",\"input\":{\"text\":\"\"},\"mode\":null,\"count\":1.5}",
            .err = error.WrongKind,
            .path = "count",
        },
        .{
            .text = "{\"session\":\"a\",\"input\":{\"text\":\"\"},\"mode\":null,\"count\":1," ++
                "\"ratio\":1} x",
            .err = error.TrailingData,
            .path = "",
        },
        .{ .text = "{\"session\":\"a\",}", .err = error.SyntaxError, .path = "" },
        .{ .text = "[]", .err = error.WrongKind, .path = "" },
    };
    for (failures) |failure| {
        var diagnostic: Diagnostic = .{};
        try testing.expectError(failure.err, decode(Params, arena, failure.text, &diagnostic));
        try testing.expectEqualStrings(failure.path, diagnostic.path());
    }
}

test "codec: nesting stops at DEPTH_MAX" {
    const Node = struct {
        children: []const @This(),
        pub const omit_empty = .{"children"};
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..scan.DEPTH_MAX + 1) |_| try text.appendSlice(arena, "{\"children\":[");
    try text.appendSlice(arena, "{}");
    for (0..scan.DEPTH_MAX + 1) |_| try text.appendSlice(arena, "]}");
    try testing.expectError(error.TooDeep, decode(Node, arena, text.items, null));

    var node: Node = .{ .children = &.{} };
    for (0..scan.DEPTH_MAX) |_| {
        const child = try arena.create(Node);
        child.* = node;
        node = .{ .children = child[0..1] };
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.TooDeep, encode(&out.writer, node));
}

test "codec: decode then encode gives the same bytes" {
    const Item = struct {
        id: []const u8,
        turn: ?[]const u8 = null,
        n: i64,
        cost: f64,
        data: Raw,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        "{\"id\":\"a\\nb\\u2028\",\"n\":-9223372036854775808,\"cost\":0.25,\"data\":{\"b\":1," ++
        "\"a\":[]}}";
    const item = try decode(Item, arena_state.allocator(), text, null);
    try expect_encoded(text, item);
}
test "wire quote matches the scalar scan" {
    const length_max = 80;
    const alignment_max = 16;
    const byte_max = 256;
    var bytes: [length_max + alignment_max]u8 align(alignment_max) = undefined;
    var random = std.Random.DefaultPrng.init(0x423795);
    for (0..alignment_max) |offset| {
        for (0..length_max + 1) |length| {
            const sample = bytes[offset..][0..length];
            random.random().bytes(sample);
            try compare_quotes(sample);
            if (length == 0) continue;
            @memset(sample, 'X');
            for (0..byte_max) |byte| {
                const at = byte % length;
                sample[at] = @intCast(byte);
                try compare_quotes(sample);
                sample[at] = 'X';
            }
        }
    }
}

fn compare_quotes(sample: []const u8) !void {
    const escaped_bytes_max = 80 * 6;
    var expected: [escaped_bytes_max]u8 = undefined;
    var actual: [escaped_bytes_max]u8 = undefined;
    var scalar: std.Io.Writer = .fixed(&expected);
    var vector: std.Io.Writer = .fixed(&actual);
    try quote_inner(false, &scalar, sample);
    try write_string_inner(&vector, sample);
    try testing.expectEqualSlices(u8, scalar.buffered(), vector.buffered());
}
