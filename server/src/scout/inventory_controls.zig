//! The controls shared by local and external inventory pages.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const ROWS_MAX = 20_000;
pub const ROOT_STRIDE = ROWS_MAX + 1;
pub const Mode = enum { definitions, tree };
const Field = enum { path, paths, depth, offset, limit, mode, watch, json };
pub const Options = struct {
    depth: u8 = 1,
    offset: u32 = 0,
    limit: u32 = ROWS_MAX,
    mode: Mode = .definitions,
    mode_set: bool = false,
    watch: bool = false,
    json: bool = false,
};
pub const Parsed = union(enum) { ready: Options, failure: []const u8 };

pub fn parse(arena: Allocator, request: Value) Allocator.Error!Parsed {
    var opts: Options = .{};
    var numeric = true;
    var mode: []const u8 = "";
    for (request.object.keys(), request.object.values()) |key, value| {
        const field = std.meta.stringToEnum(Field, key) orelse return .{
            .failure = try arena.print("unknown scout control: {s}", .{key}),
        };
        switch (field) {
            .path, .paths => {}, // Root admission checked the shape before these controls.
            .depth => {
                if (bounded(value, 1, 8)) |n| opts.depth = @intCast(n) else numeric = false;
            },
            .offset => {
                if (bounded(
                    value,
                    0,
                    std.math.maxInt(u32),
                )) |n| opts.offset = n else numeric = false;
            },
            .limit => {
                if (bounded(value, 1, ROWS_MAX)) |n| opts.limit = n else numeric = false;
            },
            .mode => {
                if (value != .string) return .{ .failure = "mode must be a string" };
                mode = value.string;
            },
            .watch, .json => {
                if (value != .bool) return .{
                    .failure = try arena.print("{s} must be a boolean", .{key}),
                };
                if (field == .json) opts.json = value.bool else opts.watch = value.bool;
            },
        }
    }
    if (!numeric) return .{ .failure = "invalid scout depth, offset or limit" };
    opts.mode_set = mode.len > 0;
    if (opts.mode_set) opts.mode = std.meta.stringToEnum(Mode, mode) orelse
        return .{ .failure = "mode must be definitions or tree" };
    return .{ .ready = opts };
}

fn bounded(value: Value, min: u32, max: u32) ?u32 {
    return if (value == .integer and value.integer >= min and value.integer <= max)
        @intCast(value.integer)
    else
        null;
}

pub fn blank_member(request: Value) bool {
    const many = request.object.get("paths") orelse return false;
    if (request.object.contains("path") or many != .array or many.array.items.len > 4) return false;
    for (many.array.items) |member| {
        if (member != .string) return false;
        if (std.mem.trim(u8, member.string, std.ascii.whitespace[0..]).len == 0) return true;
    }
    return false;
}

pub fn entered_roots(arena: Allocator, request: Value) Allocator.Error![]const []const u8 {
    if (request.object.get("paths")) |many| {
        std.debug.assert(many == .array);
        const roots = try arena.alloc([]const u8, many.array.items.len);
        for (roots, many.array.items) |*root, value| root.* = value.string;
        return roots;
    }
    const one = request.object.get("path") orelse return &.{"."};
    if (one.string.len == 0) return &.{"."};
    const roots = try arena.alloc([]const u8, 1);
    roots[0] = one.string;
    return roots;
}
