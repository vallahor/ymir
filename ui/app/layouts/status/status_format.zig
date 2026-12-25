//! The default template and the bounded lexer and layout for an edited GUI status row.
const std = @import("std");

pub const DEFAULT = "{ctx} {tokens} {cost} {fill} {more} {fill} {usage}";
pub const BYTES_MAX = @import("../../state/state.zig").STATUS_FORMAT_MAX;

pub const Kind = enum(u8) {
    text,
    space,
    separator,
    ctx,
    tokens,
    cost,
    model,
    thinking,
    mode,
    branch,
    host,
    plan,
    workflow,
    more,
    usage,
    skills,
    fill,
};
const fields: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "ctx", .ctx },
    .{ "tokens", .tokens },
    .{ "cost", .cost },
    .{ "model", .model },
    .{ "thinking", .thinking },
    .{ "mode", .mode },
    .{ "branch", .branch },
    .{ "host", .host },
    .{ "plan", .plan },
    .{ "workflow", .workflow },
    .{ "more", .more },
    .{ "usage", .usage },
    .{ "skills", .skills },
    .{ "fill", .fill },
});

const Span = struct { start: u16, end: u16 };
const SEPARATOR = "·";

/// Each piece consumes at least one source byte. Text and field arguments share one buffer.
pub const Line = struct {
    bytes: [BYTES_MAX]u8 = undefined,
    kinds: [BYTES_MAX]Kind = undefined,
    spans: [BYTES_MAX]Span = undefined,
    weights: [BYTES_MAX]f32 = undefined,
    count: u16 = 0,
    len: u16 = 0,

    pub fn parse(line: *Line, source: []const u8) void {
        std.debug.assert(source.len <= BYTES_MAX);
        line.count = 0;
        line.len = 0;
        var rest = source;
        while (rest.len > 0) {
            switch (rest[0]) {
                '|' => {
                    line.append(.fill, "", 1);
                    rest = rest[1..];
                },
                '{' => {
                    const end = std.mem.findScalar(u8, rest, '}') orelse {
                        line.append(.text, rest, 0);
                        break;
                    };
                    line.append_field(rest[0 .. end + 1]);
                    rest = rest[end + 1 ..];
                },
                else => {
                    const start = line.len;
                    while (rest.len > 0) {
                        if (rest[0] == '{' or rest[0] == '|') break;
                        if (rest[0] == '\\' and rest.len > 1) rest = rest[1..];
                        line.bytes[line.len] = rest[0];
                        line.len += 1;
                        rest = rest[1..];
                    }
                    line.split_text(start);
                },
            }
        }
    }

    pub fn text(line: *const Line, index: usize) []const u8 {
        const span = line.spans[index];
        return line.bytes[span.start..span.end];
    }

    fn piece(line: *Line, kind: Kind, span: Span, weight: f32) void {
        line.kinds[line.count] = kind;
        line.spans[line.count] = span;
        line.weights[line.count] = weight;
        line.count += 1;
    }

    fn append(line: *Line, kind: Kind, value: []const u8, weight: f32) void {
        const start = line.len;
        line.len += @intCast(value.len);
        @memcpy(line.bytes[start..line.len], value);
        line.piece(kind, .{ .start = start, .end = line.len }, weight);
    }

    fn append_field(line: *Line, raw: []const u8) void {
        const body = raw[1 .. raw.len - 1];
        const name, const arg = std.mem.cutScalar(u8, body, ':') orelse .{ body, "" };
        const kind = fields.get(name) orelse return line.append(.text, raw, 0);
        if (kind != .fill) return line.append(kind, arg, 0);
        const weight = if (arg.len == 0) 1 else std.fmt.parseFloat(f32, arg) catch 0;
        if (weight > 0 and weight <= 1000) {
            line.append(.fill, "", weight);
        } else {
            line.append(.text, raw, 0);
        }
    }

    fn split_text(line: *Line, from: u16) void {
        var start = from;
        while (start < line.len) {
            var end = start + 1;
            const kind: Kind = if (line.bytes[start] == ' ') space: {
                while (end < line.len and line.bytes[end] == ' ') end += 1;
                break :space .space;
            } else if (std.mem.startsWith(u8, line.bytes[start..line.len], SEPARATOR)) dot: {
                end = start + @as(u16, SEPARATOR.len);
                break :dot .separator;
            } else word: {
                while (end < line.len and line.bytes[end] != ' ') : (end += 1) {
                    if (std.mem.startsWith(u8, line.bytes[end..line.len], SEPARATOR)) break;
                }
                break :word .text;
            };
            line.piece(kind, .{ .start = start, .end = end }, 0);
            start = end;
        }
    }

    /// Negative widths denote absent fields. Drop one adjacent separator (right first) and
    /// its spaces; if there is no separator, drop one neighboring space run (left first).
    pub fn collapse(line: *const Line, widths: []f32) void {
        std.debug.assert(widths.len == line.count);
        // Do not skip missing fields that have not been visited yet.
        var removed: [BYTES_MAX]bool = @splat(false);
        for (widths, 0..) |width, index| {
            if (width >= 0) continue;
            removed[index] = true;
            if (line.trim_separator(&removed, index, 1)) continue;
            if (line.trim_separator(&removed, index, -1)) continue;
            for ([_]i32{ -1, 1 }) |step| {
                const space = line.neighbor(&removed, index, step) orelse continue;
                if (line.kinds[space] != .space) continue;
                removed[space] = true;
                break;
            }
        }
        for (widths, removed[0..line.count]) |*width, drop| {
            if (drop) width.* = -1;
        }
    }

    fn neighbor(line: *const Line, removed: []const bool, at: usize, step: i32) ?usize {
        var index = @as(i32, @intCast(at)) + step;
        while (index >= 0 and index < line.count) : (index += step) {
            const next: usize = @intCast(index);
            if (!removed[next]) return next;
        }
        return null;
    }

    fn trim_separator(line: *const Line, removed: []bool, at: usize, step: i32) bool {
        var index = line.neighbor(removed, at, step) orelse return false;
        const space = if (line.kinds[index] == .space) index else null;
        if (space) |before| index = line.neighbor(removed, before, step) orelse return false;
        if (line.kinds[index] != .separator) return false;
        removed[index] = true;
        if (space) |before| removed[before] = true;
        if (line.neighbor(removed, index, step)) |after| {
            if (line.kinds[after] == .space) removed[after] = true;
        }
        return true;
    }

    /// Give the remaining width to the fills by weight. More can borrow width from its
    /// neighboring fills to reach the center, but it cannot cross any other content.
    pub fn fit(line: *const Line, widths: []f32, row_width: f32) void {
        std.debug.assert(widths.len == line.count);
        var taken: f32 = 0;
        var total: f32 = 0;
        for (widths, line.weights[0..line.count]) |width, weight| {
            taken += @max(0, width);
            total += weight;
        }
        const spare = @max(0, row_width - taken);
        for (widths, line.weights[0..line.count]) |*width, weight| {
            if (weight > 0) width.* = spare * (weight / total);
        }
        var x: f32 = 0;
        for (widths, line.kinds[0..line.count], 0..) |width, kind, index| {
            if (width < 0) continue;
            if (kind == .more) {
                if (line.adjacent_fill(widths, index, -1)) |left| {
                    if (line.adjacent_fill(widths, index, 1)) |right| {
                        const move = std.math.clamp(
                            (row_width - width) / 2 - x,
                            -widths[left],
                            widths[right],
                        );
                        widths[left] += move;
                        widths[right] -= move;
                        x += move;
                    }
                }
            }
            x += width;
        }
    }

    fn adjacent_fill(line: *const Line, widths: []const f32, at: usize, step: i32) ?usize {
        var index = @as(i32, @intCast(at)) + step;
        while (index >= 0 and index < line.count) : (index += step) {
            const next: usize = @intCast(index);
            if (widths[next] < 0 or line.kinds[next] == .space) continue;
            return if (line.kinds[next] == .fill) next else null;
        }
        return null;
    }
};

test "status format: escapes, arguments, and unsupported fields" {
    const testing = std.testing;
    var line: Line = undefined;
    line.parse("\\{\\|\\\\ · {usage:wk}|{fill:2}{notice}{fill:0}{open");
    try testing.expectEqual(10, line.count);
    try testing.expectEqualStrings("{|\\", line.text(0));
    try testing.expectEqual(.separator, line.kinds[2]);
    try testing.expectEqual(.usage, line.kinds[4]);
    try testing.expectEqualStrings("wk", line.text(4));
    try testing.expectEqual(1, line.weights[5]);
    try testing.expectEqual(2, line.weights[6]);
    try testing.expectEqualStrings("{notice}", line.text(7));
    try testing.expectEqualStrings("{fill:0}", line.text(8));
    try testing.expectEqualStrings("{open", line.text(9));
    line.parse(&(@as([BYTES_MAX]u8, @splat('|'))));
    try testing.expectEqual(BYTES_MAX, line.count);
}

// no reference test: the field list (status_format_setting.zig FIELDS) offers {model}.
test "status format: {model} is the model field, not text" {
    var line: Line = undefined;
    line.parse("{model} · x");
    try std.testing.expectEqual(5, line.count);
    try std.testing.expectEqualStrings("model", @tagName(line.kinds[0]));
    try std.testing.expectEqualStrings("", line.text(0));
    try std.testing.expectEqual(.separator, line.kinds[2]);
}

test "status format: empty fields take a separator and fills share the remainder" {
    var line: Line = undefined;
    line.parse("left · {ctx} · {cost}|{fill:2}right");
    var widths = [_]f32{ 4, 1, 1, 1, -1, 1, 1, 1, 3, 0, 0, 5 };
    line.collapse(&widths);
    try std.testing.expectEqualSlices(f32, &.{ 1, 1, -1, -1, -1, -1, 3 }, widths[2..9]);
    line.fit(&widths, 24);
    try std.testing.expectEqualSlices(f32, &.{ 3, 6 }, widths[9..11]);
    line.fit(&widths, 10);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0 }, widths[9..11]);
}

test "status format: fillers can center More" {
    var line: Line = undefined;
    line.parse("left|{more}|right");
    var widths = [_]f32{ 30, 0, 50, 0, 10 };
    line.fit(&widths, 150);
    try std.testing.expectEqualSlices(f32, &.{ 30, 20, 50, 40, 10 }, &widths);
}
