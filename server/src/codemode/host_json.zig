//! The JSON value codec for host-side codemode inputs, not Lua's `json.decode`.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Scanner = std.json.Scanner;
const Value = std.json.Value;

pub const ParseError = std.json.ParseError(Scanner) || error{NumberOutOfRange};

/// Parse one complete JSON value. The result and scratch allocations are arena-owned.
pub fn parse(arena: Allocator, input: []const u8) ParseError!Value {
    var source: NumberSource = .{ .scanner = .initCompleteInput(arena, input) };
    defer source.scanner.deinit();
    return std.json.parseFromTokenSourceLeaky(Value, arena, &source, .{
        .max_value_len = input.len,
    });
}

const NumberSource = struct {
    scanner: Scanner,

    pub const NextError = Scanner.NextError;
    pub const PeekError = Scanner.PeekError;
    pub const AllocError = Scanner.AllocError || error{NumberOutOfRange};

    pub fn next(source: *NumberSource) NextError!std.json.Token {
        return source.scanner.next();
    }

    pub fn nextAllocMax(
        source: *NumberSource,
        arena: Allocator,
        allocate: std.json.AllocWhen,
        max_value_len: usize,
    ) AllocError!std.json.Token {
        const token = try source.scanner.nextAllocMax(arena, allocate, max_value_len);
        switch (token) {
            inline .number, .allocated_number => |number| try check_range(number),
            else => {},
        }
        return token;
    }
    pub fn enableDiagnostics(source: *NumberSource, diagnostics: *std.json.Diagnostics) void {
        source.scanner.enableDiagnostics(diagnostics);
    }
    pub fn saveDiagnostics(source: *const NumberSource) void {
        source.scanner.saveDiagnostics();
    }
};

fn check_range(number: []const u8) error{NumberOutOfRange}!void {
    switch (Value.parseFromNumberSlice(number)) {
        // std.json keeps unsupported integers and non-finite floats as raw JSON text.
        .number_string => return error.NumberOutOfRange,
        .float => |float| if (float == 0) {
            // A zero significand stays zero regardless of its exponent; underflow does not.
            for (number) |byte| switch (byte) {
                'e', 'E' => break,
                '1'...'9' => return error.NumberOutOfRange,
                else => {},
            };
        },
        else => {},
    }
}

// reference: src/codemode/lua_codec_test.odin:9
test "reference contract: pinned JSON codec repair cases" {
    const accepted = [_][]const u8{
        "{\"\":1}", "{\"a\\u0000b\":1}", "{\"\\u0061\":true}",
        "[null,{},[],\"é\",9223372036854775807,-9223372036854775808]",
    };
    const refused = [_][]const u8{
        "9223372036854775808",     "170141183460469231731687303715884105728",
        "-9223372036854775809",    "1e9999",
        "1e-9999",                 "[1,]",
        "{\"a\":1,}",              "null trailing",
        "{\"a\":1,\"\\u0061\":2}", "{\"a\x01\":1}",
    };
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    for (accepted) |input| {
        const parsed = try parse(arena, input);
        const encoded = try std.json.Stringify.valueAlloc(arena, parsed, .{});
        try testing.expect(std.mem.find(u8, encoded, "\\x") == null);
        _ = try parse(arena, encoded);
    }
    var differed = false;
    for (refused) |input| {
        const parsed = parse(arena, input) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        std.debug.print("input {s}: expected refusal; accepted as {t}\n", .{
            input, std.meta.activeTag(parsed),
        });
        differed = true;
    }
    try testing.expect(!differed);

    // The old Odin codec wrapped to i64 min. Zig's previous parser accepted the same
    // number as a string instead. Both must now give a range refusal at the host boundary.
    const overflow = "9223372036854775808";
    const permissive = try std.json.parseFromSliceLeaky(Value, arena, overflow, .{});
    try testing.expectEqual(.number_string, std.meta.activeTag(permissive));
    try testing.expectEqualStrings(overflow, permissive.number_string);
    try testing.expectError(error.NumberOutOfRange, parse(arena, overflow));
}
