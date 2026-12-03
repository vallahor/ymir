//! The display of a codemode script that the server sends (`x-ymir/lua_display`): the formatted
//! text, the map from its byte boundaries to those of the script, and its colors. A display that
//! does not fit its script, or that breaks a limit, is refused: the client shows the script.
//!
//! The checks are those of `src/api/lua_display.odin` (`lua_display_read`) at a0301b53d.
//! Version 1: map runs are `[count, source boundary, step (0 or 1)]`; colors are
//! `[start, end, palette index]` with the palette `wire.HighlightRole`. Version 2 adds the
//! executed structure, which this client does not read: it keeps the display.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("wire.zig");

pub const VERSION: i64 = 1;
pub const VERSION_EXECUTED: i64 = 2;
pub const SOURCE_MAX: u32 = 16 * 1024;
pub const TEXT_MAX: u32 = 128 * 1024;
pub const RUNS_MAX: u32 = 8192;
pub const COLORS_MAX: u32 = 8192;
/// The palette index at most: the last highlight role.
pub const COLOR_MAX: u32 = std.enums.values(wire.HighlightRole).len - 1;

/// A display that fits its script. `source` and `text` are slices of the read JSON value.
pub const Display = struct {
    source: []const u8,
    text: []const u8,
    map: []const [3]u32,
    colors: []const [3]u32,
};

/// The display in `value` when it is a valid display of `source`; null otherwise. The checks
/// come before any allocation of the map.
pub fn read(arena: Allocator, value: Value, source: []const u8) Allocator.Error!?Display {
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    const version = integer_of(object.get("version")) orelse return null;
    if (version != VERSION and version != VERSION_EXECUTED) return null;
    const src = string_of(object.get("source")) orelse return null;
    const text = string_of(object.get("text")) orelse return null;
    const maps = array_of(object.get("map")) orelse return null;
    const colors = array_of(object.get("colors")) orelse return null;
    if (!std.mem.eql(u8, src, source)) return null;
    if (src.len == 0 or src.len > SOURCE_MAX) return null;
    if (text.len == 0 or text.len > TEXT_MAX) return null;
    if (maps.len == 0 or maps.len > RUNS_MAX) return null;
    if (colors.len > COLORS_MAX) return null;
    if (!std.unicode.utf8ValidateSlice(src) or !std.unicode.utf8ValidateSlice(text)) return null;
    var total: usize = 0;
    var last: usize = 0;
    for (maps) |item| {
        const run = triple(item) orelse return null;
        const count = run[0];
        const base = run[1];
        const step = run[2];
        if (count == 0 or step > 1 or count > text.len + 1 - total) return null;
        if (base < last or base > src.len) return null;
        last = base + (count - 1) * step;
        if (last > src.len or (total == 0 and base != 0)) return null;
        for (0..count) |j| {
            if (boundary(text, total + j) and !boundary(src, base + j * step)) return null;
        }
        total += count;
    }
    if (total != text.len + 1) return null;
    // The printer omits trailing white space: the script ends in white space only.
    for (src[last..]) |c| {
        if (c != ' ' and (c < '\t' or c > '\r')) return null;
    }
    last = 0;
    for (colors) |item| {
        const color = triple(item) orelse return null;
        if (color[0] < last or color[1] <= color[0] or color[1] > text.len) return null;
        if (color[2] > COLOR_MAX) return null;
        if (!boundary(text, color[0]) or !boundary(text, color[1])) return null;
        last = color[1];
    }
    const map_out = try arena.alloc([3]u32, maps.len);
    for (map_out, maps) |*out, item| out.* = triple(item).?;
    const colors_out = try arena.alloc([3]u32, colors.len);
    for (colors_out, colors) |*out, item| out.* = triple(item).?;
    return .{ .source = src, .text = text, .map = map_out, .colors = colors_out };
}

/// The source boundary of each display boundary (`text.len + 1` items).
pub fn positions(arena: Allocator, display: Display) Allocator.Error![]u32 {
    const out = try arena.alloc(u32, display.text.len + 1);
    var at: usize = 0;
    for (display.map) |run| {
        for (0..run[0]) |j| {
            out[at] = run[1] + @as(u32, @intCast(j)) * run[2];
            at += 1;
        }
    }
    std.debug.assert(at == out.len);
    return out;
}

/// Byte `i` of `s` starts a character, or is its end.
fn boundary(s: []const u8, i: usize) bool {
    return i == 0 or i == s.len or s[i] & 0xc0 != 0x80;
}

fn triple(value: Value) ?[3]u32 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return null,
    };
    if (items.len != 3) return null;
    var out: [3]u32 = undefined;
    for (&out, items) |*slot, item| {
        const n = switch (item) {
            .integer => |n| n,
            else => return null,
        };
        if (n < 0 or n > TEXT_MAX) return null;
        slot.* = @intCast(n);
    }
    return out;
}

fn integer_of(value: ?Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |n| n,
        else => null,
    };
}

fn string_of(value: ?Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn array_of(value: ?Value) ?[]const Value {
    return switch (value orelse return null) {
        .array => |array| array.items,
        else => null,
    };
}

const testing = std.testing;

fn parse(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{});
}

// reference: src/api/lua_display_test.odin:40
test "lua display: validation of the wire display" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const valid = "{\"version\":1,\"source\":\"x=1\",\"text\":\"x = 1\"," ++
        "\"map\":[[1,0,0],[2,1,0],[2,2,0],[1,3,0]],\"colors\":[[0,1,10],[4,5,5]]}";
    const display = (try read(arena, try parse(arena, valid), "x=1")) orelse
        return error.NotRead;
    try testing.expectEqual(4, display.map.len);
    try testing.expectEqualStrings("x = 1", display.text);
    try testing.expect(try read(arena, try parse(arena, valid), "x=2") == null);
    const pairs = [_][2][]const u8{
        .{ "\"version\":1", "\"version\":3" },
        .{ "[2,1,0]", "[2,1,2]" },
        .{ "[2,2,0]", "[2,0,0]" },
        .{ "[1,3,0]", "[1,4,0]" },
        .{ "[1,3,0]", "[2,3,0]" },
        .{ "[1,0,0]", "[1,1,0]" },
        .{ "[0,1,10]", "[0,6,10]" },
        .{ "[0,1,10]", "[0,1,999]" },
        .{ "[2,1,0]", "[-1,1,0]" },
        .{ "[2,1,0]", "[99999999999999999,1,0]" },
    };
    for (pairs) |pair| {
        const bad = try std.mem.replaceOwned(u8, arena, valid, pair[0], pair[1]);
        try testing.expect(try read(arena, try parse(arena, bad), "x=1") == null);
    }
    const unicode_bad = [_][]const u8{
        "{\"version\":1,\"source\":\"é\",\"text\":\"é\",\"map\":[[1,0,0],[2,1,0]],\"colors\":[]}",
        "{\"version\":1,\"source\":\"é\",\"text\":\"ab\",\"map\":[[2,0,1],[1,2,0]],\"colors\":[]}",
        "{\"version\":1,\"source\":\"é\",\"text\":\"é\",\"map\":[[3,0,1]],\"colors\":[[0,1,1]]}",
    };
    for (unicode_bad) |bad| {
        try testing.expect(try read(arena, try parse(arena, bad), "é") == null);
    }
    const unicode_ok =
        "{\"version\":1,\"source\":\"é\",\"text\":\"é\",\"map\":[[3,0,1]],\"colors\":[[0,2,1]]}";
    try testing.expect(try read(arena, try parse(arena, unicode_ok), "é") != null);
    // Omitted display tokens still need an explicit terminal source boundary.
    const omitted =
        "{\"version\":1,\"source\":\"x=1;\",\"text\":\"x=1\"," ++
        "\"map\":[[3,0,1],[1,4,0]],\"colors\":[]}";
    try testing.expect(try read(arena, try parse(arena, omitted), "x=1;") != null);
    for ([_][]const u8{ "x=1;", "x=1;execute()", "x=1-- comment" }) |src| {
        const payload = try arena.print(
            "{{\"version\":1,\"source\":\"{s}\",\"text\":\"x=1\",\"map\":[[4,0,1]],\"colors\":[]}}",
            .{src},
        );
        try testing.expect(try read(arena, try parse(arena, payload), src) == null);
    }
    for ([_][]const u8{ "text", "source" }) |field| {
        var object = try parse(arena, valid);
        const big = try arena.alloc(u8, TEXT_MAX + 1);
        @memset(big, 'x');
        try object.object.put(arena, field, .{ .string = big });
        try testing.expect(try read(arena, object, "x=1") == null);
    }
    var runs: std.ArrayList(u8) = .empty;
    for (0..RUNS_MAX) |_| try runs.appendSlice(arena, "[1,0,0],");
    const oversize = try arena.print(
        "{{\"version\":1,\"source\":\"x=1\",\"text\":\"x = 1\"," ++
            "\"map\":[{s}[1,0,0]],\"colors\":[]}}",
        .{runs.items},
    );
    try testing.expect(try read(arena, try parse(arena, oversize), "x=1") == null);
}
