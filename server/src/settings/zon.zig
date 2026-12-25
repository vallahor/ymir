//! The ZON form of a settings file: `parse` reads one into a JSON value, the form that the
//! layers use, and `write_string` and `write_name` write its text. A settings key set is open,
//! so the text is read as a tree (`std.zig.Zoir`), not into a Zig type.
//!
//! ZON has one empty literal, `.{}`, for an object and for an array: the caller tells `parse`
//! which one it is. An enum literal (`.full`) reads as its name.

const std = @import("std");
const scan = @import("../wire/scan.zig");
const Value = std.json.Value;
const Zoir = std.zig.Zoir;

/// The values go on as wire documents, so they nest no deeper.
pub const DEPTH_MAX: u32 = scan.DEPTH_MAX;

pub const Error = error{
    OutOfMemory,
    /// Not ZON, or a value that JSON does not have; `Diagnostics` holds the reason.
    InvalidZon,
};

pub const Diagnostics = struct {
    line: u32 = 1,
    column: u32 = 1,
    /// The reason, in the parse arena.
    message: []const u8 = "",
};

/// What an empty literal `.{}` is.
pub const Empty = enum { object, array };

/// A checked ZON text.
pub const Tree = struct {
    zoir: Zoir,

    /// The members of the root struct; null: the root is not a struct.
    pub fn root(tree: *const Tree) ?Members {
        return switch (Zoir.Node.Index.root.get(&tree.zoir)) {
            .empty_literal => .{ .names = &.{}, .first = .root },
            .struct_literal => |object| .{ .names = object.names, .first = object.vals.start },
            else => null,
        };
    }

    pub fn name(tree: *const Tree, members: Members, position: u32) []const u8 {
        return members.names[position].get(&tree.zoir);
    }

    /// The value of one member of the root, in `arena`.
    pub fn value(
        tree: *const Tree,
        arena: std.mem.Allocator,
        members: Members,
        position: u32,
        empty: Empty,
    ) Error!Value {
        const range: Zoir.Node.Index.Range = .{
            .start = members.first,
            .len = @intCast(members.names.len),
        };
        return value_of(arena, &tree.zoir, range.at(position), empty, 1);
    }
};

pub const Members = struct {
    names: []const Zoir.NullTerminatedString,
    first: Zoir.Node.Index,
};

/// Parses `text`, which the caller has limited in size; the tree and each value live in `arena`.
pub fn parse(
    arena: std.mem.Allocator,
    text: []const u8,
    diagnostics: *Diagnostics,
) Error!Tree {
    const source = try arena.dupeSentinel(u8, text, 0);
    try check_tokens(source, diagnostics);
    const ast = try std.zig.Ast.parse(arena, source, .{ .mode = .zon });
    const zoir = try std.zig.ZonGen.generate(arena, ast, .{});
    if (zoir.hasCompileErrors()) {
        const first = zoir.compile_errors[0];
        const at = if (first.token.unwrap()) |token|
            ast.tokenStart(token) + first.node_or_offset
        else
            ast.tokenStart(ast.firstToken(@fromBackingInt(first.node_or_offset)));
        return fail(diagnostics, text, at, first.msg.get(&zoir));
    }
    for (zoir.nodes.items(.tag), zoir.nodes.items(.ast_node)) |tag, node| switch (tag) {
        .pos_inf, .neg_inf, .nan, .char_literal => return fail(
            diagnostics,
            text,
            ast.tokenStart(ast.firstToken(node)),
            "a settings value cannot be inf, nan or a character",
        ),
        else => {},
    };
    if (!std.unicode.utf8ValidateSlice(zoir.string_bytes))
        return fail(diagnostics, text, 0, "a string is not valid UTF-8");
    return .{ .zoir = zoir };
}

/// Admits only the tokens of a ZON value and limits the nesting: the std parser recurses once
/// per level, so a file must not choose the depth.
fn check_tokens(source: [:0]const u8, diagnostics: *Diagnostics) Error!void {
    if (!std.unicode.utf8ValidateSlice(source))
        return fail(diagnostics, source, 0, "the text is not valid UTF-8");
    var tokenizer: std.zig.Tokenizer = .init(source);
    var depth: u32 = 0;
    var after_minus = false;
    // Each token but the last is at least one byte.
    for (0..source.len + 1) |_| {
        const token = tokenizer.next();
        const minus = token.tag == .minus;
        switch (token.tag) {
            .eof => return,
            .l_brace => {
                if (depth == DEPTH_MAX)
                    return fail(diagnostics, source, token.loc.start, "the values nest too deep");
                depth += 1;
            },
            .r_brace => depth -|= 1,
            .minus => if (after_minus)
                return fail(diagnostics, source, token.loc.start, "unexpected token"),
            .period,
            .equal,
            .comma,
            .identifier,
            .string_literal,
            .multiline_string_literal_line,
            .number_literal,
            => {},
            else => return fail(diagnostics, source, token.loc.start, "unexpected token"),
        }
        after_minus = minus;
    }
}

/// Recursion: `check_tokens` limits the nesting to DEPTH_MAX.
fn value_of(
    arena: std.mem.Allocator,
    zoir: *const Zoir,
    index: Zoir.Node.Index,
    empty: Empty,
    depth: u32,
) Error!Value {
    if (depth > DEPTH_MAX) return error.InvalidZon;
    switch (index.get(zoir)) {
        .true => return .{ .bool = true },
        .false => return .{ .bool = false },
        .null => return .null,
        .int_literal => |literal| switch (literal) {
            .small => |small| return .{ .integer = small },
            .big => |big| {
                if (big.toInt(i64)) |integer| return .{ .integer = integer } else |_| {}
                return .{ .number_string = try big.toStringAlloc(arena, 10, .lower) };
            },
        },
        .float_literal => |float| return .{ .float = @floatCast(float) },
        .enum_literal => |name| return .{ .string = name.get(zoir) },
        .string_literal => |string| return .{ .string = string },
        .empty_literal => return switch (empty) {
            .object => .{ .object = .empty },
            .array => .{ .array = .empty },
        },
        .array_literal => |range| {
            var array: std.json.Array = try .initCapacity(arena, range.len);
            for (0..range.len) |position| array.appendAssumeCapacity(
                try value_of(arena, zoir, range.at(@intCast(position)), empty, depth + 1),
            );
            return .{ .array = array };
        },
        .struct_literal => |object| {
            var members: std.json.ObjectMap = .empty;
            try members.ensureTotalCapacity(arena, object.names.len);
            for (object.names, 0..) |name, position| members.putAssumeCapacity(
                name.get(zoir),
                try value_of(arena, zoir, object.vals.at(@intCast(position)), empty, depth + 1),
            );
            return .{ .object = members };
        },
        // `parse` refuses these.
        .pos_inf, .neg_inf, .nan, .char_literal => return error.InvalidZon,
    }
}

fn fail(diagnostics: *Diagnostics, text: []const u8, at: usize, message: []const u8) Error {
    const before = text[0..@min(at, text.len)];
    const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |end| end + 1 else 0;
    diagnostics.* = .{
        .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1),
        .column = @intCast(before.len - line_start + 1),
        .message = message,
    };
    return error.InvalidZon;
}

/// `.name`, with `@""` around a name that is not an identifier.
pub fn write_name(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('.');
    if (std.zig.isValidId(name)) return w.writeAll(name);
    try w.writeByte('@');
    try write_string(w, name);
}

/// A string literal. Text that is not ASCII stays readable: only the bytes that a literal
/// cannot hold are escaped.
pub fn write_string(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...31, 127 => try w.print("\\x{x:0>2}", .{byte}),
        else => try w.writeByte(byte),
    };
    try w.writeByte('"');
}

const testing = std.testing;

/// The JSON text of the member `name` of `text`.
fn member_json(arena: std.mem.Allocator, text: []const u8, empty: Empty) ![]const u8 {
    var diagnostics: Diagnostics = .{};
    const tree = try parse(arena, text, &diagnostics);
    const members = tree.root() orelse return error.NotAStruct;
    return std.json.Stringify.valueAlloc(arena, try tree.value(arena, members, 0, empty), .{});
}

test "settings zon: each value kind reads as its JSON value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ ".{ .a = .full }", "\"full\"" },
        .{ ".{ .a = \"\\x41ção\\n\" }", "\"Ação\\n\"" },
        .{
            ".{ .a = .{ 1, -2, true, false, null, 9223372036854775807 } }",
            "[1,-2,true,false,null,9223372036854775807]",
        },
        .{ ".{ .a = .{ .@\"b c\" = .{ .d = 0x10 } }, // a comment\n}", "{\"b c\":{\"d\":16}}" },
        .{ ".{ .a = .{} }", "{}" },
    }) |case| try testing.expectEqualStrings(case[1], try member_json(arena, case[0], .object));
    const nested = try member_json(arena, ".{ .a = .{ .b = .{} } }", .array);
    try testing.expectEqualStrings("{\"b\":[]}", nested);
}

test "settings zon: a bad text names its place, and the nesting has a limit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: Diagnostics = .{};
    for ([_]struct { []const u8, u32, u32 }{
        // `1` and `.b` read as one field access, so the place is the `=` after them.
        .{ ".{\n    .a = 1\n    .b = 2,\n}", 3, 8 },
        .{ ".{ .a = 1,\n .a = 2 }", 1, 5 },
        .{ ".{ .a = nan }", 1, 9 },
        .{ ".{ .a = --1 }", 1, 10 },
        .{ ".{ .a = @import(\"b\") }", 1, 9 },
        .{ "{\"mode\":\"full\"}", 1, 8 },
    }) |case| {
        const text, const line, const column = case;
        try testing.expectError(error.InvalidZon, parse(arena, text, &diagnostics));
        errdefer std.debug.print("{s}: {d}:{d} {s}\n", .{
            text, diagnostics.line, diagnostics.column, diagnostics.message,
        });
        try testing.expectEqual(line, diagnostics.line);
        try testing.expectEqual(column, diagnostics.column);
        try testing.expect(diagnostics.message.len > 0);
    }
    const levels = 100_000;
    const deep = try arena.alloc(u8, 2 * levels);
    for (0..levels) |level| deep[2 * level ..][0..2].* = ".{".*;
    try testing.expectError(error.InvalidZon, parse(arena, deep, &diagnostics));
    try testing.expectEqualStrings("the values nest too deep", diagnostics.message);
}
