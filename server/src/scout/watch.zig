//! Session-owned watches. Only successful explicit inventory calls register a baseline.
const Watches = @This();
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const query = @import("query.zig");
const controls = @import("inventory_controls.zig");
const Entry = struct {
    key: []const u8,
    args: []const u8,
    body: []const u8,
    json: bool,
    pending: bool = false,
};
pub const COUNT_MAX = 3;
pub const QUERY_MAX = 4096;
pub const BYTES_MAX = 24 * 1024;
gpa: Allocator,
io: std.Io,
mutex: std.Io.Mutex = .init,
items: [COUNT_MAX]Entry = undefined,
count: u8 = 0,

pub fn clear(w: *Watches) void {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    for (w.items[0..w.count]) |entry| w.free(entry);
    w.count = 0;
}
fn free(w: *Watches, entry: Entry) void {
    w.gpa.free(entry.key);
    w.gpa.free(entry.args);
    w.gpa.free(entry.body);
}
pub fn folded(w: *Watches) void {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    for (w.items[0..w.count]) |*entry| entry.pending = true;
}
fn number(v: Value, field: []const u8, fallback: i64) i64 {
    const x = v.object.get(field) orelse return fallback;
    return if (x == .integer) x.integer else 0;
}
fn string(v: Value, field: []const u8) []const u8 {
    return query.string_of(v.object.get(field)) orelse "";
}
pub fn key(arena: Allocator, cwd: []const u8, request: Value) Allocator.Error!?[]const u8 {
    if (request != .object) return null;
    for ([_][]const u8{ "focus", "queries", "expand", "run", "investigation_id" }) |name| {
        if (request.object.get(name) != null) return null;
    }
    if (request.object.get("path") != null or request.object.get("paths") != null) {
        const parsed = try query.parse_roots(arena, request, cwd);
        if (parsed == .failure) return null;
    }
    const paths = try controls.entered_roots(arena, request);
    const canonical = try arena.alloc([]const u8, paths.len);
    for (paths, canonical) |path, *out| out.* = try std.fs.path.resolve(arena, &.{ cwd, path });
    const mode = string(request, "mode");
    const encoded = try std.json.Stringify.valueAlloc(arena, .{
        .path = canonical,
        .pattern = string(request, "pattern"),
        .symbol = string(request, "symbol"),
        .mode = if (mode.len == 0) "definitions" else mode,
        .depth = number(request, "depth", 1),
        .offset = number(request, "offset", 0),
        .limit = number(request, "limit", controls.ROWS_MAX),
    }, .{});
    return if (encoded.len <= QUERY_MAX) encoded else null;
}

pub fn stop(w: *Watches, id: []const u8) void {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    for (w.items[0..w.count], 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.key, id)) continue;
        w.free(entry);
        @memmove(w.items[i .. w.count - 1], w.items[i + 1 .. w.count]);
        w.count -= 1;
        return;
    }
}

pub fn capture(w: *Watches, id: []const u8, args: []const u8, json: bool, text: []const u8) Allocator.Error!void {
    std.debug.assert(id.len <= QUERY_MAX);
    std.debug.assert(args.len <= QUERY_MAX);
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    var at: usize = w.count;
    for (w.items[0..w.count], 0..) |entry, i| {
        if (std.mem.eql(u8, entry.key, id)) at = i;
    }
    if (at == COUNT_MAX) return;
    const kept = try w.gpa.dupe(u8, id);
    errdefer w.gpa.free(kept);
    const recipe = try w.gpa.dupe(u8, args);
    errdefer w.gpa.free(recipe);
    const body = try w.gpa.dupe(u8, clipped(text));
    if (at < w.count) w.free(w.items[at]) else w.count += 1;
    w.items[at] = .{ .key = kept, .args = recipe, .json = json, .body = body };
}
fn clipped(text: []const u8) []const u8 {
    var end = @min(text.len, BYTES_MAX);
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}
fn stable(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var lsp = false;
    while (lines.index != null and lines.index.? < text.len) {
        const line = lines.next().?;
        if (std.mem.startsWith(u8, line, "[LSP ")) {
            lsp = true;
            continue;
        }
        if (lsp and std.mem.startsWith(u8, line, "  ")) continue;
        lsp = false;
        if (std.mem.startsWith(u8, line, "[relation ")) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

pub const Change = struct {
    index: u8,
    notice: []const u8,
    saved: ?[]const u8,
};

/// Copy the new baseline without changing the live entry.
/// The receiver holds the table lock from staging through publication.
pub fn changed(
    w: *Watches,
    arena: Allocator,
    i: usize,
    text: []const u8,
) Allocator.Error!?Change {
    const entry = w.items[i];
    const body = clipped(text);
    if (!entry.pending) {
        const previous = try stable(arena, entry.body);
        if (std.mem.eql(u8, previous, try stable(arena, body))) return null;
    }
    return .{
        .index = @intCast(i),
        .notice = try arena.print("[scout watch result]\nQuery: {s}\n{s}\n[/scout watch result]", .{
            entry.key, body,
        }),
        .saved = try w.gpa.dupe(u8, body),
    };
}

pub const Batch = struct {
    table: ?*Watches,
    changes: [COUNT_MAX]Change = undefined,
    count: u8 = 0,

    pub fn commit(batch: *Batch, change: *Change) void {
        const w = batch.table.?;
        const entry = &w.items[change.index];
        w.gpa.free(entry.body);
        entry.body = change.saved.?;
        change.saved = null;
        entry.pending = false;
    }

    pub fn deinit(batch: *Batch) void {
        const w = batch.table orelse return;
        for (batch.changes[0..batch.count]) |change| {
            if (change.saved) |saved| w.gpa.free(saved);
        }
        w.mutex.unlock(w.io);
        batch.* = undefined;
    }
};
