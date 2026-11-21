//! Compile-verified examples for references/simd-parsing.md (Zig 0.17.1).
//! Run: zig test checks/simd.zig  (also with -OReleaseFast: the vector paths must agree)
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

// 1. Vector width. `suggestVectorLength` is null when the target has no usable SIMD: keep the
// scalar loop then. A fixed fallback width keeps the tests the same on every target.
const lanes = std.simd.suggestVectorLength(u8) orelse 16;
const Bytes = @Vector(lanes, u8);
const Mask = @Int(.unsigned, lanes);

// 2. Early-exit scan: index of the first byte below 0x20, or `bytes.len`. One compare per
// block, the mask as an integer, `@ctz` for the position, then a scalar tail.
fn find_control_scalar(bytes: []const u8) usize {
    for (bytes, 0..) |byte, index| {
        if (byte < 0x20) return index;
    }
    return bytes.len;
}

fn find_control(bytes: []const u8) usize {
    var index: usize = 0;
    while (index + lanes <= bytes.len) : (index += lanes) {
        const block: Bytes = bytes[index..][0..lanes].*;
        const mask: Mask = @bitCast(block < @as(Bytes, @splat(0x20)));
        if (mask != 0) return index + @ctz(mask);
    }
    return index + find_control_scalar(bytes[index..]);
}

// 3. Count without a branch per byte.
fn count_control_scalar(bytes: []const u8) usize {
    var count: usize = 0;
    for (bytes) |byte| count += @intFromBool(byte < 0x20);
    return count;
}

fn count_control(bytes: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index + lanes <= bytes.len) : (index += lanes) {
        const block: Bytes = bytes[index..][0..lanes].*;
        count += std.simd.countTrues(block < @as(Bytes, @splat(0x20)));
    }
    return count + count_control_scalar(bytes[index..]);
}

// 4. Differential test: the fast path against the scalar reference on seeded random input,
// for every length and start offset around the vector width, with the match at every position.
test "vector scan equals scalar scan" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var storage: [4 * lanes + 3]u8 = undefined;
    for (0..storage.len) |start| {
        for (0..storage.len - start + 1) |len| {
            const bytes = storage[start..][0..len];
            for (bytes) |*byte| byte.* = random.intRangeAtMost(u8, 0x20, 0xff);
            try std.testing.expectEqual(len, find_control(bytes));
            if (len == 0) continue;
            bytes[random.uintLessThan(usize, len)] = random.uintLessThan(u8, 0x20);
            errdefer std.debug.print("start={d} len={d} bytes={x}\n", .{ start, len, bytes });
            try std.testing.expectEqual(find_control_scalar(bytes), find_control(bytes));
            try std.testing.expectEqual(count_control_scalar(bytes), count_control(bytes));
        }
    }
}

// 5. Comptime table: one load per byte replaces a chain of range checks. A fast path for the
// common class sits in front of the table and must give the same answer as the table.
const Class = enum(u8) { other, digit, alpha, space };
const class_table: [256]Class = table: {
    var table: [256]Class = @splat(.other);
    for ('0'..'9' + 1) |c| table[c] = .digit;
    for ('a'..'z' + 1) |c| table[c] = .alpha;
    for ('A'..'Z' + 1) |c| table[c] = .alpha;
    table['_'] = .alpha;
    for (" \t\r\n") |c| table[c] = .space;
    break :table table;
};

fn classify(byte: u8) Class {
    if (byte -% 'a' < 26) return .alpha; // fast path: lower-case letters are the common case
    return class_table[byte];
}

test "fast path equals the table for every byte" {
    for (0..256) |byte| {
        try std.testing.expectEqual(class_table[byte], classify(@intCast(byte)));
    }
}

// 6. State machine as a comptime `[state][256]` table, driven by a loop that keeps its state
// in locals and writes back once. The handler is a comptime type: `handler.on` takes the
// event as a comptime value, so each call site compiles to the one matching branch, and an
// optional hook is found with `@hasDecl`. No vtable, no runtime dispatch.
const State = enum(u8) { ground, number, word };
const state_count = @typeInfo(State).@"enum".field_names.len;
const transitions: [state_count][256]State = table: {
    var table: [state_count][256]State = @splat(@splat(.ground));
    for (0..state_count) |state| {
        for (0..256) |byte| table[state][byte] = switch (class_table[byte]) {
            .digit => if (state == @backingInt(State.word)) .word else .number,
            .alpha => .word,
            .space, .other => .ground,
        };
    }
    break :table table;
};

const Event = enum { number, word };
fn Payload(comptime event: Event) type {
    return switch (event) {
        .number => u64,
        .word => []const u8,
    };
}

fn Scanner(comptime Handler: type) type {
    return struct {
        handler: Handler,
        state: State = .ground,
        token_start: u32 = 0,
        const Self = @This();

        fn feed(self: *Self, input: []const u8) void {
            var state = self.state; // locals: the fields are not reloaded per byte
            var token_start = self.token_start;
            for (input, 0..) |byte, index| {
                const next = transitions[@backingInt(state)][byte];
                if (next == state) continue;
                self.emit(state, input[token_start..index]);
                state = next;
                token_start = @intCast(index);
            }
            self.emit(state, input[token_start..]);
            self.state = .ground;
            self.token_start = 0;
        }

        fn emit(self: *Self, state: State, token: []const u8) void {
            switch (state) {
                .ground => {},
                .number => self.handler.on(.number, parse_decimal(token)),
                .word => {
                    if (comptime @hasDecl(Handler, "on_raw")) self.handler.on_raw(token);
                    self.handler.on(.word, token);
                },
            }
        }
    };
}

fn parse_decimal(digits: []const u8) u64 {
    assert(digits.len > 0);
    var value: u64 = 0;
    for (digits) |digit| value = value *| 10 +| (digit - '0');
    return value;
}

const Totals = struct {
    sum: u64 = 0,
    words: u32 = 0,

    fn on(self: *Totals, comptime event: Event, payload: Payload(event)) void {
        switch (event) { // resolved at compile time per call site
            .number => self.sum += payload,
            .word => self.words += 1,
        }
    }
};

test "table-driven scanner with a comptime handler" {
    var scanner: Scanner(Totals) = .{ .handler = .{} };
    scanner.feed("add 12 and 30 to x9");
    try std.testing.expectEqual(42, scanner.handler.sum);
    try std.testing.expectEqual(4, scanner.handler.words);
}

// 7. Specialize on a comptime bool and select the variant once per slice. The common variant
// is inlined, the rare one stays out of line. The failure path is cold and never inlined.
const Slot = packed struct(u64) { value: u32 = 0, style: u16 = 0, _padding: u16 = 0 };

fn fill(slots: []Slot, values: []const u32, style: u16) void {
    assert(slots.len == values.len);
    if (style != 0) {
        return @call(.never_inline, fill_variant, .{ true, slots, values, style });
    }
    return @call(.always_inline, fill_variant, .{ false, slots, values, style });
}

fn fill_variant(comptime styled: bool, slots: []Slot, values: []const u32, style: u16) void {
    for (slots, values) |*slot, value| {
        slot.* = .{ .value = value, .style = if (styled) style else 0 };
    }
}

noinline fn report_invalid(count: *u32) void {
    @branchHint(.cold);
    count.* += 1;
}

fn sum_valid(values: []const u32, limit: u32, invalid_count: *u32) u64 {
    var total: u64 = 0;
    for (values) |value| {
        if (value > limit) {
            @branchHint(.unlikely);
            report_invalid(invalid_count);
            continue;
        }
        total += value;
    }
    return total;
}

test "comptime variants and a cold failure path" {
    var slots: [3]Slot = undefined;
    fill(&slots, &.{ 1, 2, 3 }, 0);
    try std.testing.expectEqual(0, slots[2].style);
    fill(&slots, &.{ 1, 2, 3 }, 5);
    try std.testing.expectEqual(5, slots[2].style);
    var invalid_count: u32 = 0;
    try std.testing.expectEqual(3, sum_valid(&.{ 1, 99, 2 }, 10, &invalid_count));
    try std.testing.expectEqual(1, invalid_count);
}

// 8. Bulk work on packed values: view the slots as their backing integers. One masked compare
// answers "does any slot have a style" for a whole block; a zero fill is one u64 `@memset`.
const style_mask: u64 = @as(u64, std.math.maxInt(u16)) << @bitOffsetOf(Slot, "style");

fn any_styled(slots: []const Slot) bool {
    const words: []const u64 = @ptrCast(slots);
    const word_lanes = comptime std.simd.suggestVectorLength(u64) orelse 2;
    const Words = @Vector(word_lanes, u64);
    var index: usize = 0;
    while (index + word_lanes <= words.len) : (index += word_lanes) {
        const block: Words = words[index..][0..word_lanes].*;
        if (@reduce(.Or, block & @as(Words, @splat(style_mask))) != 0) return true;
    }
    for (words[index..]) |word| {
        if (word & style_mask != 0) return true;
    }
    return false;
}

test "masked compare on the backing integer" {
    var slots: [37]Slot = @splat(.{ .value = 0xffff_ffff });
    try std.testing.expect(!any_styled(&slots));
    for (0..slots.len) |index| {
        slots[index].style = 1;
        try std.testing.expect(any_styled(&slots));
        slots[index].style = 0;
    }
    @memset(@as([]u64, @ptrCast(&slots)), 0);
    try std.testing.expectEqual(0, slots[36].value);
}

// 9. Wide sum with several accumulators: independent adds per iteration, one reduce at the
// end. Measured against the scalar loop in references/simd-parsing.md.
fn sum_scalar(items: []const u32) u32 {
    var total: u32 = 0;
    for (items) |item| total +%= item;
    return total;
}

fn sum_vector(items: []const u32) u32 {
    const width = comptime std.simd.suggestVectorLength(u32) orelse 4;
    const Words = @Vector(width, u32);
    var sums: [4]Words = @splat(@splat(0));
    var index: usize = 0;
    while (index + 4 * width <= items.len) : (index += 4 * width) {
        inline for (0..4) |k| sums[k] +%= @as(Words, items[index + k * width ..][0..width].*);
    }
    var total: u32 = @reduce(.Add, sums[0] +% sums[1] +% sums[2] +% sums[3]);
    for (items[index..]) |item| total +%= item;
    return total;
}

// 10. A benchmark step: `noinline` isolates the loop under test and a fixed alignment removes
// the effect of where the linker places it.
noinline fn benchmark_step(items: []const u32) align(64) u32 {
    return sum_vector(items);
}

test "vector sum equals scalar sum" {
    try std.testing.expectEqual(0, @intFromPtr(&benchmark_step) % 64);
    var prng: std.Random.DefaultPrng = .init(7);
    var items: [1000]u32 = undefined;
    for (&items) |*item| item.* = prng.random().int(u32);
    for ([_]usize{ 0, 1, 15, 16, 17, 63, 64, 65, 1000 }) |len| {
        try std.testing.expectEqual(sum_scalar(items[0..len]), sum_vector(items[0..len]));
    }
}
