//! A JSON document as flat arrays: the dynamic value for scripts and for JSON whose shape no
//! type names.
//!
//! Nodes live in one `MultiArrayList`; a container's children are a range of `extra` (one node
//! index per array element, three words per object member: name offset, name length, value
//! node). Strings and member names are unescaped once into `bytes`. Object members keep their
//! text order, so encoding a parsed document keeps the member byte order.

const std = @import("std");
const assert = std.debug.assert;
const scan = @import("scan.zig");
const codec = @import("codec.zig");

pub const Tag = enum(u8) { null, false, true, integer, float, string, array, object };

pub const Index = enum(u32) {
    root = 0,
    _,
};

/// Payload by tag: integer and float hold the 64 bits in `a` (low) and `b` (high); string holds
/// the offset and length in `bytes`; array and object hold the start in `extra` and the count.
const Node = struct {
    tag: Tag,
    a: u32,
    b: u32,
};

pub const ParseError = scan.Error || error{ TrailingData, DocumentTooLarge } || std.mem.Allocator.Error;

pub const Member = struct {
    name: []const u8,
    value: Index,
};

pub const Document = struct {
    nodes: std.MultiArrayList(Node).Slice,
    extra: []const u32,
    bytes: []const u8,

    /// Parses `text`, one JSON value with optional whitespace around it.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) ParseError!Document {
        if (text.len > std.math.maxInt(u32) / 4) return error.DocumentTooLarge;
        var builder: Builder = .{ .gpa = gpa, .text = text };
        defer builder.scratch.deinit(gpa);
        errdefer builder.nodes.deinit(gpa);
        errdefer builder.extra.deinit(gpa);
        errdefer builder.bytes.deinit(gpa);
        // Unescaped text is never longer than its escaped form.
        try builder.bytes.ensureTotalCapacity(gpa, text.len);
        try builder.run();
        const extra = try builder.extra.toOwnedSlice(gpa);
        errdefer gpa.free(extra);
        const bytes = try builder.bytes.toOwnedSlice(gpa);
        return .{ .nodes = builder.nodes.toOwnedSlice(), .extra = extra, .bytes = bytes };
    }

    pub fn deinit(document: *Document, gpa: std.mem.Allocator) void {
        document.nodes.deinit(gpa);
        gpa.free(document.extra);
        gpa.free(document.bytes);
        document.* = undefined;
    }

    pub fn tag(document: *const Document, index: Index) Tag {
        return document.nodes.items(.tag)[@backingInt(index)];
    }

    fn word(document: *const Document, index: Index) u64 {
        const at = @backingInt(index);
        return @as(u64, document.nodes.items(.b)[at]) << 32 | document.nodes.items(.a)[at];
    }

    pub fn integer(document: *const Document, index: Index) i64 {
        assert(document.tag(index) == .integer);
        return @bitCast(document.word(index));
    }

    /// The value of an integer or a float as f64.
    pub fn number(document: *const Document, index: Index) f64 {
        return switch (document.tag(index)) {
            .integer => @floatFromInt(document.integer(index)),
            .float => @bitCast(document.word(index)),
            else => unreachable,
        };
    }

    pub fn string(document: *const Document, index: Index) []const u8 {
        assert(document.tag(index) == .string);
        const at = @backingInt(index);
        const offset = document.nodes.items(.a)[at];
        return document.bytes[offset..][0..document.nodes.items(.b)[at]];
    }

    /// The element count of an array or the member count of an object.
    pub fn len(document: *const Document, index: Index) u32 {
        const kind = document.tag(index);
        assert(kind == .array or kind == .object);
        return document.nodes.items(.b)[@backingInt(index)];
    }

    pub fn element(document: *const Document, index: Index, position: u32) Index {
        assert(document.tag(index) == .array);
        assert(position < document.len(index));
        const start = document.nodes.items(.a)[@backingInt(index)];
        return @fromBackingInt(document.extra[start + position]);
    }

    pub fn member(document: *const Document, index: Index, position: u32) Member {
        assert(document.tag(index) == .object);
        assert(position < document.len(index));
        const start = document.nodes.items(.a)[@backingInt(index)] + position * 3;
        const offset = document.extra[start];
        return .{
            .name = document.bytes[offset..][0..document.extra[start + 1]],
            .value = @fromBackingInt(document.extra[start + 2]),
        };
    }

    /// The value of the last member named `name`.
    pub fn find(document: *const Document, index: Index, name: []const u8) ?Index {
        var position = document.len(index);
        while (position > 0) {
            position -= 1;
            const entry = document.member(index, position);
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    /// Writes the value at `index` as compact JSON, members in their stored order.
    pub fn encode(document: *const Document, w: *std.Io.Writer, index: Index) codec.EncodeError!void {
        const Frame = struct { node: Index, next: u32 };
        var stack: [scan.DEPTH_MAX]Frame = undefined;
        var depth: u32 = 0;
        if (try document.write_open(w, index)) {
            stack[0] = .{ .node = index, .next = 0 };
            depth = 1;
        }
        // Each pass writes one child or closes one container; the node count bounds the loop.
        var pass: usize = 0;
        while (depth > 0 and pass <= document.nodes.len * 2) : (pass += 1) {
            const frame = &stack[depth - 1];
            const object = document.tag(frame.node) == .object;
            if (frame.next == document.len(frame.node)) {
                try w.writeByte(if (object) '}' else ']');
                depth -= 1;
                continue;
            }
            if (frame.next > 0) try w.writeByte(',');
            var child: Index = undefined;
            if (object) {
                const entry = document.member(frame.node, frame.next);
                try codec.write_string(w, entry.name);
                try w.writeByte(':');
                child = entry.value;
            } else child = document.element(frame.node, frame.next);
            frame.next += 1;
            if (try document.write_open(w, child)) {
                if (depth == scan.DEPTH_MAX) return error.TooDeep;
                stack[depth] = .{ .node = child, .next = 0 };
                depth += 1;
            }
        }
    }

    /// Writes a scalar or an empty container whole, or the opening of a container with
    /// children; true for the latter.
    fn write_open(document: *const Document, w: *std.Io.Writer, index: Index) codec.EncodeError!bool {
        switch (document.tag(index)) {
            .null => try w.writeAll("null"),
            .false => try w.writeAll("false"),
            .true => try w.writeAll("true"),
            .integer => try w.print("{d}", .{document.integer(index)}),
            .float => try codec.write_float(w, document.number(index)),
            .string => try codec.write_string(w, document.string(index)),
            .array, .object => |kind| {
                const count = document.len(index);
                try w.writeByte(if (kind == .object) '{' else '[');
                if (count > 0) return true;
                try w.writeByte(if (kind == .object) '}' else ']');
            },
        }
        return false;
    }
};

const Builder = struct {
    gpa: std.mem.Allocator,
    text: []const u8,
    nodes: std.MultiArrayList(Node) = .empty,
    extra: std.ArrayList(u32) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    /// The children of open containers, in order; a container takes its range at its close.
    scratch: std.ArrayList(u32) = .empty,

    const Frame = struct { node: u32, scratch_start: u32, object: bool };

    fn run(builder: *Builder) ParseError!void {
        const text = builder.text;
        var stack: [scan.DEPTH_MAX]Frame = undefined;
        var depth: u32 = 0;
        var index = scan.skip_whitespace(text, 0);
        // Each pass reads one value and moves `index` forward: text.len + 1 passes bound it.
        var pass: usize = 0;
        while (pass <= text.len) : (pass += 1) {
            if (index >= text.len) return error.SyntaxError;
            var value: u32 = undefined;
            switch (text[index]) {
                '{', '[' => |open| {
                    const object = open == '{';
                    if (depth == scan.DEPTH_MAX) return error.TooDeep;
                    value = try builder.add_node(if (object) .object else .array, 0, 0);
                    index = scan.skip_whitespace(text, index + 1);
                    if (index < text.len and text[index] == @as(u8, if (object) '}' else ']')) {
                        index += 1;
                    } else {
                        stack[depth] = .{
                            .node = value,
                            .scratch_start = @intCast(builder.scratch.items.len),
                            .object = object,
                        };
                        depth += 1;
                        if (object) index = try builder.add_key(index);
                        continue;
                    }
                },
                '"' => {
                    const token = try scan.string_end(text, index);
                    const span = builder.add_bytes(text[index + 1 .. token.end - 1]);
                    value = try builder.add_node(.string, span.offset, span.len);
                    index = token.end;
                },
                't' => {
                    index = try scan.literal_end(text, index, "true");
                    value = try builder.add_node(.true, 0, 0);
                },
                'f' => {
                    index = try scan.literal_end(text, index, "false");
                    value = try builder.add_node(.false, 0, 0);
                },
                'n' => {
                    index = try scan.literal_end(text, index, "null");
                    value = try builder.add_node(.null, 0, 0);
                },
                '-', '0'...'9' => {
                    const end = try scan.number_end(text, index);
                    value = try builder.add_number(text[index..end]);
                    index = end;
                },
                else => return error.SyntaxError,
            }
            while (depth > 0) {
                const top = &stack[depth - 1];
                try builder.scratch.append(builder.gpa, value);
                index = scan.skip_whitespace(text, index);
                if (index >= text.len) return error.SyntaxError;
                if (text[index] == ',') {
                    index = scan.skip_whitespace(text, index + 1);
                    if (top.object) index = try builder.add_key(index);
                    break;
                }
                if (text[index] != @as(u8, if (top.object) '}' else ']')) return error.SyntaxError;
                index += 1;
                try builder.close(top.*);
                value = top.node;
                depth -= 1;
            } else {
                if (scan.skip_whitespace(text, index) != text.len) return error.TrailingData;
                return;
            }
        }
        return error.SyntaxError;
    }

    fn add_node(builder: *Builder, kind: Tag, a: u32, b: u32) ParseError!u32 {
        const index: u32 = @intCast(builder.nodes.len);
        try builder.nodes.append(builder.gpa, .{ .tag = kind, .a = a, .b = b });
        return index;
    }

    fn add_number(builder: *Builder, token: []const u8) ParseError!u32 {
        if (std.mem.findAny(u8, token, ".eE") == null) {
            if (std.fmt.parseInt(i64, token, 10)) |whole| {
                const bits: u64 = @bitCast(whole);
                return builder.add_node(.integer, @truncate(bits), @intCast(bits >> 32));
            } else |_| {}
        }
        const float = std.fmt.parseFloat(f64, token) catch return error.SyntaxError;
        const bits: u64 = @bitCast(float);
        return builder.add_node(.float, @truncate(bits), @intCast(bits >> 32));
    }

    const Span = struct { offset: u32, len: u32 };

    /// Unescapes a string's inside into `bytes`; the capacity was reserved for the whole text.
    fn add_bytes(builder: *Builder, inner: []const u8) Span {
        const offset = builder.bytes.items.len;
        assert(builder.bytes.capacity - offset >= inner.len);
        const out = builder.bytes.unusedCapacitySlice()[0..inner.len];
        const count = scan.unescape(inner, out);
        builder.bytes.items.len += count;
        return .{ .offset = @intCast(offset), .len = @intCast(count) };
    }

    /// Reads `"name":` at `start` into scratch; returns the start of the value.
    fn add_key(builder: *Builder, start: usize) ParseError!usize {
        const text = builder.text;
        if (start >= text.len or text[start] != '"') return error.SyntaxError;
        const token = try scan.string_end(text, start);
        const colon = scan.skip_whitespace(text, token.end);
        if (colon >= text.len or text[colon] != ':') return error.SyntaxError;
        const span = builder.add_bytes(text[start + 1 .. token.end - 1]);
        try builder.scratch.appendSlice(builder.gpa, &.{ span.offset, span.len });
        return scan.skip_whitespace(text, colon + 1);
    }

    fn close(builder: *Builder, frame: Frame) ParseError!void {
        const children = builder.scratch.items[frame.scratch_start..];
        const width: usize = if (frame.object) 3 else 1;
        assert(children.len % width == 0);
        const start: u32 = @intCast(builder.extra.items.len);
        try builder.extra.appendSlice(builder.gpa, children);
        builder.nodes.items(.a)[frame.node] = start;
        builder.nodes.items(.b)[frame.node] = @intCast(@divExact(children.len, width));
        builder.scratch.shrinkRetainingCapacity(frame.scratch_start);
    }
};

const testing = std.testing;

test "document: parse, read and encode" {
    const text =
        \\ {"b":[1,-2.5,"x\u00e9",true,false,null,{},[]],"a":{"n":-9223372036854775808,"big":1e400},
        \\  "a":{"z":0}, "e":"" }
    ;
    var document = try Document.parse(testing.allocator, text);
    defer document.deinit(testing.allocator);
    try testing.expectEqual(Tag.object, document.tag(.root));
    try testing.expectEqual(@as(u32, 4), document.len(.root));
    const list = document.find(.root, "b").?;
    try testing.expectEqual(@as(u32, 8), document.len(list));
    try testing.expectEqual(@as(i64, 1), document.integer(document.element(list, 0)));
    try testing.expectEqual(@as(f64, -2.5), document.number(document.element(list, 1)));
    try testing.expectEqualStrings("xé", document.string(document.element(list, 2)));
    const last_a = document.find(.root, "a").?;
    try testing.expectEqual(@as(i64, 0), document.integer(document.find(last_a, "z").?));
    const first_a = document.member(.root, 1).value;
    try testing.expectEqual(std.math.minInt(i64), document.integer(document.find(first_a, "n").?));
    try testing.expectEqual(Tag.float, document.tag(document.find(first_a, "big").?));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // 1e400 parses as infinity, which has no JSON form.
    try testing.expectError(error.NonFiniteFloat, document.encode(&out.writer, .root));
    out.clearRetainingCapacity();
    try document.encode(&out.writer, list);
    try testing.expectEqualStrings("[1,-2.5,\"xé\",true,false,null,{},[]]", out.written());
}

test "document: encode keeps member order and nesting" {
    const text = "{\"z\":{\"y\":[[{\"x\":[]}],{}],\"a\":\"\\n\"},\"b\":1.5e-7}";
    var document = try Document.parse(testing.allocator, text);
    defer document.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try document.encode(&out.writer, .root);
    try testing.expectEqualStrings("{\"z\":{\"y\":[[{\"x\":[]}],{}],\"a\":\"\\n\"},\"b\":1.5e-07}", out.written());
}

test "document: errors free everything" {
    const bad = [_][]const u8{ "", "{", "[1,]", "{\"a\" 1}", "[1] 2", "{\"a\":[1,{\"b\":tru}]}" };
    for (bad) |text| {
        try testing.expect(std.meta.isError(Document.parse(testing.allocator, text)));
    }
    var deep: [scan.DEPTH_MAX * 2 + 2]u8 = undefined;
    @memset(deep[0 .. scan.DEPTH_MAX + 1], '[');
    @memset(deep[scan.DEPTH_MAX + 1 ..], ']');
    try testing.expectError(error.TooDeep, Document.parse(testing.allocator, &deep));
    var ok = try Document.parse(testing.allocator, deep[1 .. deep.len - 1]);
    ok.deinit(testing.allocator);
}

test "document: allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, parse_and_free, .{});
}

fn parse_and_free(gpa: std.mem.Allocator) !void {
    var document = try Document.parse(gpa, "{\"a\":[1,{\"b\":\"c\"}],\"d\":null}");
    document.deinit(gpa);
}
