//! A query of the workflow context as data: the tool, its fields and the methods on its result.
//! The server makes the Lua text from it, so a caller cannot give text that runs.

const std = @import("std");
const ChainMethod = @import("../codemode/lazy_collection.zig").ChainMethod;

const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, InvalidContext };

pub const Query = struct {
    tool: Tool,
    fields: []const Field = &.{},
    steps: []const Step = &.{},
};

/// The tools of a stored query: each one only reads.
pub const Tool = enum { files, symbols, grep, read };

pub const Field = struct { name: Name, value: Literal };

pub const Name = enum {
    path,
    lines,
    glob,
    depth,
    lang,
    kind,
    into,
    name,
    pattern,
    regex,
    icase,
    extract,
    multiline,
    kinds,
    context,
    body,
    binary,
    huge,
};

pub const Step = struct { method: ChainMethod, args: []const Literal = &.{} };

/// The method only makes new rows. A new method is named here before a stored query can have it.
fn is_pure(method: ChainMethod) bool {
    return switch (method) {
        // With a new name as its argument it edits the files of the rows.
        .rename => false,
        .where,
        .where_any,
        .having,
        .filter,
        .reject,
        .select,
        .extend,
        .pluck,
        .map,
        .flat_map,
        .sort_by,
        .order_by,
        .take,
        .limit,
        .drop,
        .offset,
        .agg,
        .top,
        .count_by,
        .uniq,
        .distinct,
        .group_by,
        .index_by,
        .partition,
        .reverse,
        .compact,
        .chunk,
        .zip,
        .slice,
        .stats,
        .join_by,
        .inner_join,
        .left_join,
        .semi_join,
        .intersect,
        .anti_join,
        .except,
        .top_per,
        .window,
        .extract,
        .concat,
        .union_all,
        .@"union",
        .enumerate,
        .pick,
        => true,
    };
}

pub const Literal = union(enum) {
    nil: void,
    bool: bool,
    int: i64,
    float: f64,
    text: []const u8,
    list: []const Literal,
    table: []const Entry,
    query: *const Query,
};

pub const Entry = struct { key: Key, value: Literal };

pub const Key = union(enum) { name: []const u8, at: i64 };

/// The Lua expression of `query`. The depth of a decoded query has the JSON limit of
/// `workflow_context.decode`, and of a captured one the limit of the capture.
pub fn lua_text(arena: Allocator, query: Query) Error![]const u8 {
    var writer: Writer = .{ .arena = arena };
    try writer.query(query);
    return writer.out.items;
}

const Writer = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn query(w: *Writer, q: Query) Error!void {
        try w.out.print(w.arena, "{t}{{", .{q.tool});
        for (q.fields, 0..) |field, i| {
            if (i > 0) try w.text(", ");
            try w.out.print(w.arena, "{t}=", .{field.name});
            try w.literal(field.value);
        }
        try w.text("}");
        for (q.steps) |step| {
            if (!is_pure(step.method)) return error.InvalidContext;
            try w.out.print(w.arena, ":{t}(", .{step.method});
            for (step.args, 0..) |arg, i| {
                if (i > 0) try w.text(", ");
                try w.literal(arg);
            }
            try w.text(")");
        }
    }

    fn literal(w: *Writer, v: Literal) Error!void {
        switch (v) {
            .nil => try w.text("nil"),
            .bool => |b| try w.text(if (b) "true" else "false"),
            .int => |n| try w.out.print(w.arena, "{d}", .{n}),
            .float => |n| {
                // Lua has no word for these: "inf" would be the name of a global.
                if (!std.math.isFinite(n)) return error.InvalidContext;
                try w.out.print(w.arena, "{e}", .{n});
            },
            .text => |bytes| try w.string(bytes),
            .list => |items| {
                try w.text("{");
                for (items, 0..) |item, i| {
                    if (i > 0) try w.text(", ");
                    try w.literal(item);
                }
                try w.text("}");
            },
            .table => |entries| {
                try w.text("{");
                for (entries, 0..) |entry, i| {
                    if (i > 0) try w.text(", ");
                    switch (entry.key) {
                        .name => |key| try w.name(key),
                        .at => |at| try w.out.print(w.arena, "[{d}]=", .{at}),
                    }
                    try w.literal(entry.value);
                }
                try w.text("}");
            },
            .query => |inner| try w.query(inner.*),
        }
    }

    fn text(w: *Writer, bytes: []const u8) Allocator.Error!void {
        try w.out.appendSlice(w.arena, bytes);
    }

    /// `key=`, or `["key"]=` for a key that is not a Lua name.
    fn name(w: *Writer, key: []const u8) Allocator.Error!void {
        if (is_name(key)) {
            try w.text(key);
        } else {
            try w.text("[");
            try w.string(key);
            try w.text("]");
        }
        try w.text("=");
    }

    fn string(w: *Writer, bytes: []const u8) Allocator.Error!void {
        try w.out.append(w.arena, '"');
        for (bytes) |byte| switch (byte) {
            '"', '\\' => try w.out.appendSlice(w.arena, &.{ '\\', byte }),
            '\n' => try w.out.appendSlice(w.arena, "\\n"),
            0...9, 11...31, 127 => try w.out.print(w.arena, "\\{d:0>3}", .{byte}),
            else => try w.out.append(w.arena, byte),
        };
        try w.out.append(w.arena, '"');
    }
};

const KEYWORDS: std.StaticStringMap(void) = .initComptime(.{
    .{"and"},   .{"break"},    .{"do"},     .{"else"},   .{"elseif"}, .{"end"},   .{"false"},
    .{"for"},   .{"function"}, .{"goto"},   .{"if"},     .{"in"},     .{"local"}, .{"nil"},
    .{"not"},   .{"or"},       .{"repeat"}, .{"return"}, .{"then"},   .{"true"},  .{"until"},
    .{"while"},
});

fn is_name(key: []const u8) bool {
    if (key.len == 0 or std.ascii.isDigit(key[0])) return false;
    for (key) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return !KEYWORDS.has(key);
}
