//! Compile-verified examples for SKILL.md and the references (Zig 0.17.1): tagged unions, a
//! union state machine, decl literals, slices and loops, packed structs, enum containers, errors.
//! Run: zig test checks/lang.zig  (also with -OReleaseFast)
const std = @import("std");
const assert = std.debug.assert;

// 1. Tagged union: struct payloads, methods on the union, pointer capture, tag capture.
const Shape = union(enum) {
    empty,
    circle: struct { radius: u32 },
    rect: struct { width: u32, height: u32 },

    pub const Kind = std.meta.Tag(Shape);

    pub fn area(shape: Shape) u32 {
        return switch (shape) {
            .empty => 0,
            .circle => |circle| 3 * circle.radius * circle.radius,
            .rect => |rect| rect.width * rect.height,
        };
    }

    pub fn scale(shape: *Shape, by: u32) void {
        switch (shape.*) {
            .empty => {},
            .circle => |*circle| circle.radius *= by,
            .rect => |*rect| {
                rect.width *= by;
                rect.height *= by;
            },
        }
    }

    /// Bytes of the active payload: one arm, compiled once per variant.
    pub fn payload_size(shape: Shape) usize {
        return switch (shape) {
            inline else => |payload, tag| comptime size: {
                assert(@TypeOf(payload) == @FieldType(Shape, @tagName(tag)));
                break :size @sizeOf(@TypeOf(payload));
            },
        };
    }
};

comptime {
    assert(@sizeOf(Shape) == 12); // the largest payload (8) + the tag, not the sum
    assert(@sizeOf(Shape.Kind) == 1);
}

test "tagged union: methods, pointer capture, tag compare, inline else" {
    var shape: Shape = .{ .rect = .{ .width = 2, .height = 3 } };
    shape.scale(2);
    try std.testing.expectEqual(24, shape.area());
    try std.testing.expect(shape == .rect);
    try std.testing.expectEqual(Shape.Kind.rect, std.meta.activeTag(shape));
    try std.testing.expectEqual(8, shape.payload_size());
    const made = @unionInit(Shape, "circle", .{ .radius = 1 });
    try std.testing.expectEqual(3, made.area());
    const none: Shape = .empty;
    try std.testing.expectEqual(0, none.payload_size());
}

// 2. A state machine: the state is a tagged union (each state holds its own data) and the
// loop is a labeled switch. `continue :sw next` jumps to the arm of the next state.
const Scan = union(enum) {
    start,
    digits: u32,
    done: u32,
    failed,
};

fn parse_decimal(text: []const u8) error{Invalid}!u32 {
    var index: usize = 0;
    sw: switch (Scan{ .start = {} }) {
        .start => continue :sw if (text.len > 0) .{ .digits = 0 } else .failed,
        .digits => |value| {
            if (index == text.len) continue :sw .{ .done = value };
            const digit = std.fmt.charToDigit(text[index], 10) catch continue :sw .failed;
            index += 1;
            continue :sw .{ .digits = value * 10 + digit };
        },
        .done => |value| return value,
        .failed => return error.Invalid,
    }
}

test "state machine: union states and a labeled switch" {
    try std.testing.expectEqual(1205, try parse_decimal("1205"));
    try std.testing.expectError(error.Invalid, parse_decimal("12x"));
    try std.testing.expectError(error.Invalid, parse_decimal(""));
}

// 3. Decl literals and result types: `.name` looks the declaration up in the result type,
// also through `?T` and `E!T`.
const Limit = struct {
    count_max: u32,

    pub const none: Limit = .{ .count_max = std.math.maxInt(u32) };

    pub fn of(count_max: u32) Limit {
        return .{ .count_max = count_max };
    }

    pub fn parse(text: []const u8) error{Invalid}!Limit {
        return .{ .count_max = std.fmt.parseInt(u32, text, 10) catch return error.Invalid };
    }
};

const Options = struct { limit: Limit = .none, fallback: ?Limit = null };

test "decl literals" {
    const gpa = std.testing.allocator;
    const options: Options = .{ .limit = .of(8), .fallback = .none };
    try std.testing.expectEqual(8, options.limit.count_max);
    const parsed: Limit = try .parse("12");
    try std.testing.expectEqual(12, parsed.count_max);
    var list: std.ArrayList(u8) = try .initCapacity(gpa, 4);
    defer list.deinit(gpa);
    list.appendSliceAssumeCapacity("abcd");
    try std.testing.expectEqualStrings("abcd", list.items);
}

// 4. Arrays, slices, sentinels, `@splat`, multi-object `for`, destructuring.
test "slices and loops" {
    var grid: [2][3]u8 = @splat(@splat('.'));
    grid[1][2] = '#';
    try std.testing.expectEqualStrings("..#", &grid[1]);

    const a = [_]u32{ 1, 2, 3 };
    const b = [_]u32{ 10, 20, 30 };
    var sum: [3]u32 = undefined;
    for (&sum, a, b, 0..) |*out, x, y, i| out.* = x + y + @as(u32, @intCast(i));
    try std.testing.expectEqualSlices(u32, &.{ 11, 23, 35 }, &sum);

    const text: []const u8 = "key=value";
    const key, const value = std.mem.cutScalar(u8, text, '=').?;
    try std.testing.expectEqualStrings("key", key);
    try std.testing.expectEqualStrings("value", value);

    const head: *const [3]u8 = text[0..3]; // comptime-known bounds give a pointer to an array
    try std.testing.expectEqual([3]u8, @TypeOf(head.*));
    const window = text[4..][0..5]; // start, then a comptime length
    try std.testing.expectEqualStrings("value", window);

    var buffer: [8]u8 = undefined;
    const z = try std.mem.printSentinel(&buffer, "{s}", .{"abc"}, 0);
    try std.testing.expectEqual([:0]u8, @TypeOf(z));
    const from_c: [*:0]const u8 = z.ptr;
    try std.testing.expectEqualStrings("abc", std.mem.span(from_c));
}

// 5. A packed struct is an integer with named bits.
const Style = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    color: u3 = 0,
    _reserved: u3 = 0,
};

test "packed struct" {
    const style: Style = .{ .bold = true, .color = 5 };
    try std.testing.expectEqual(0b101_0_1, @backingInt(style));
    const back: Style = @fromBackingInt(0b101_0_1);
    try std.testing.expect(style == back);
    try std.testing.expectEqual(2, @bitOffsetOf(Style, "color"));
}

// 6. Enum-keyed containers: an integer set, an array and a map with no hashing.
const Permission = enum { read, write, execute };

test "EnumSet, EnumArray, EnumMap" {
    var granted: std.EnumSet(Permission) = .initMany(&.{ .read, .write });
    granted.remove(.write);
    try std.testing.expect(granted.contains(.read));
    try std.testing.expect(!granted.contains(.write));
    try std.testing.expect(granted.subsetOf(.initOne(.read)));

    var uses: std.EnumArray(Permission, u32) = .initFill(0);
    uses.getPtr(.read).* += 2;
    try std.testing.expectEqual(2, uses.get(.read));

    var owner: std.EnumMap(Permission, []const u8) = .init(.{ .execute = "root" });
    owner.put(.read, "all");
    try std.testing.expectEqual(2, owner.count());
    try std.testing.expect(owner.get(.write) == null);
}

// 7. Errors: a narrowed `else` capture; a failure count with `errdefer`.
const ReadError = error{ NotFound, TooLarge };
const OpenError = ReadError || error{Denied};

fn read(n: u32) ReadError!u32 {
    return if (n == 0) error.NotFound else if (n > 9) error.TooLarge else n;
}

fn open(n: u32, failures: *u32) OpenError!u32 {
    errdefer failures.* += 1;
    const value = read(n) catch |err| switch (err) {
        error.NotFound => return error.Denied,
        else => |rest| {
            comptime assert(@TypeOf(rest) == error{TooLarge});
            return rest;
        },
    };
    return value;
}

test "errors" {
    var failures: u32 = 0;
    try std.testing.expectEqual(3, try open(3, &failures));
    try std.testing.expectError(error.Denied, open(0, &failures));
    try std.testing.expectError(error.TooLarge, open(10, &failures));
    try std.testing.expectEqual(2, failures);
}
