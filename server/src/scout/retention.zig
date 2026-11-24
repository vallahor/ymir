//! Keep exact identities, source versions and the original roots, not source bodies.
const std = @import("std");
const packet = @import("packet.zig");
const query = @import("query.zig");
const Store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn retain(
    store: *Store,
    arena: Allocator,
    io: std.Io,
    session: []const u8,
    request: Value,
    result: *query.Result,
    now_ms: i64,
    library_roots: []const @import("../harness/library_roots.zig").Root,
) Allocator.Error!void {
    if (session.len == 0) return;
    var symbols: [Store.TARGETS_MAX]packet.Symbol = undefined;
    var count: usize = 0;
    gather: for (result.packet.queries.items) |found| for (found.groups.items) |group| {
        for (group.symbols.items) |symbol| {
            for (symbols[0..count]) |old| {
                if (same_symbol(old, symbol)) break;
            } else {
                symbols[count] = symbol;
                count += 1;
                if (count == Store.TARGETS_MAX) break :gather;
            }
        }
    };
    if (count == 0) {
        result.packet.retention = .no_targets;
        return;
    }
    if (session.len > Store.SESSION_BYTES_MAX or store.root.len > Store.LABEL_BYTES_MAX) {
        result.packet.retention = .{ .unavailable = "retention identity limit" };
        return;
    }
    const result_id = try store.new_handle(arena, io);
    const identities = try arena.alloc(packet.RetainedTarget, count);
    var targets: [Store.TARGETS_MAX]Store.Target = undefined;
    var bytes = 2 * session.len + store.root.len + Store.ID_OVERHEAD_BYTES;
    for (symbols[0..count], identities, targets[0..count], 0..) |symbol, *identity, *target, index| {
        if (symbol.path.len > Store.LABEL_BYTES_MAX) {
            result.packet.retention = .{ .unavailable = "retention path limit" };
            return;
        }
        const recipe = try encode_recipe(arena, request, symbol);
        bytes += symbol.path.len + recipe.len + session.len + Store.ID_OVERHEAD_BYTES;
        if (bytes > Store.METADATA_BYTES_MAX) {
            result.packet.retention = .{ .unavailable = "retention metadata limit" };
            return;
        }
        const id = try arena.print("{s}:t{d}", .{ result_id, index + 1 });
        const version = result.source_version(symbol.path) orelse 0;
        identity.* = .{
            .id = id,
            .path = symbol.path,
            .name = symbol.name,
            .first = symbol.first,
            .last = symbol.last,
            .version = version,
            .body = .@"omitted; expand body",
        };
        for (result.packet.queries.items) |found| for (found.groups.items) |group| {
            for (group.ranges.items) |span| {
                if (span.first != symbol.first) continue;
                if (!std.mem.eql(u8, span.path, symbol.path)) continue;
                if (!std.mem.eql(u8, span.name, symbol.name)) continue;
                identity.body = if (span.last == symbol.last) .present else .truncated;
            }
        };
        target.* = .{ .id = id, .path = symbol.path, .recipe_json = recipe, .version = version };
    }
    _ = (try store.put(arena, .{
        .session = session,
        .result_id = result_id,
        .targets = targets[0..count],
        .library_rooted = library_roots.len > 0,
        .library_roots = library_roots,
    }, now_ms)) orelse return;
    result.packet.retention = .{ .available = .{ .result_id = result_id, .targets = identities } };
}

fn same_symbol(left: packet.Symbol, right: packet.Symbol) bool {
    return left.first == right.first and left.last == right.last and
        std.mem.eql(u8, left.path, right.path) and std.mem.eql(u8, left.name, right.name);
}

fn encode_recipe(arena: Allocator, request: Value, symbol: packet.Symbol) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    write_recipe(&json, request, symbol) catch return error.OutOfMemory;
    return out.written();
}

fn write_recipe(json: *std.json.Stringify, request: Value, symbol: packet.Symbol) std.Io.Writer.Error!void {
    try json.beginObject();
    for ([_][]const u8{ "path", "paths" }) |key| {
        if (query.get(request, key)) |value| {
            try json.objectField(key);
            try json.write(value);
        }
    }
    try json.objectField("queries");
    try json.beginArray();
    try json.write(.{
        .id = "expanded",
        .op = "body",
        .path = symbol.path,
        .symbol = symbol.name,
        .target = .{
            .path = symbol.path,
            .name = symbol.name,
            .first = symbol.first,
        },
    });
    try json.endArray();
    try json.endObject();
}
