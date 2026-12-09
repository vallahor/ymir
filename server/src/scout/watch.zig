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
    return switch (x) {
        .integer => x.integer,
        .float => |f| if (f >= -0x1p63 and f < 0x1p63) @intFromFloat(f) else 0,
        else => 0,
    };
}
fn string(v: Value, field: []const u8) []const u8 {
    return query.string_of(v.object.get(field)) orelse "";
}
pub fn key(arena: Allocator, cwd: []const u8, request: Value) Allocator.Error!?[]const u8 {
    if (request != .object or controls.blank_member(request)) return null;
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

pub const Registration = struct {
    key: []const u8,
    args: []const u8,
    json: bool,
    body: []const u8,
};

pub fn capture(
    w: *Watches,
    id: []const u8,
    args: []const u8,
    json: bool,
    text: []const u8,
) Allocator.Error!void {
    try w.accept(&.{.{ .key = id, .args = args, .json = json, .body = text }});
}

/// A subagent packet can deliver up to four recipes. Install them together.
pub fn accept(w: *Watches, registrations: []const Registration) Allocator.Error!void {
    w.mutex.lockUncancelable(w.io);
    defer w.mutex.unlock(w.io);
    var staged: [COUNT_MAX]?Entry = @splat(null);
    defer for (staged) |entry| {
        if (entry) |e| w.free(e);
    };
    var count = w.count;
    for (registrations) |registration| {
        const at = for (staged[0..count], 0..) |entry, i| {
            const key_bytes = if (entry) |e| e.key else w.items[i].key;
            if (std.mem.eql(u8, key_bytes, registration.key)) break i;
        } else count;
        if (at == COUNT_MAX) continue;
        const kept = try w.gpa.dupe(u8, registration.key);
        errdefer w.gpa.free(kept);
        const args = try w.gpa.dupe(u8, registration.args);
        errdefer w.gpa.free(args);
        const body = try w.gpa.dupe(u8, clipped(registration.body));
        if (staged[at]) |old| w.free(old);
        staged[at] = .{ .key = kept, .args = args, .json = registration.json, .body = body };
        if (at == count) count += 1;
    }
    for (staged[0..count], 0..) |*entry, at| {
        if (entry.*) |e| {
            if (at < w.count) w.free(w.items[at]);
            w.items[at] = e;
            entry.* = null;
        }
    }
    w.count = count;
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
        const raw = lines.next().?;
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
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

// reference: src/agent_core/scout_watch_test.odin:48
test "reference scout: watch stability ignores relation and navigation rows" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const head = "[answer stage: scan]\n";
    const tail = "map.odin (2 lines) odin\n  2-2 struct Alpha\n[end of selected rows]\n";
    const confirmed = head ++
        "[relation map.odin:2-2 -> map.odin:2-2; reference; LSP confirmed]\n" ++
        "[LSP map.odin: confirmed; 1 symbol; lsp{}]\n" ++
        "  [navigation confirmed: 1 edge]\n  map.odin:2-2 struct Alpha\n" ++ tail;
    const timeout = head ++ "[LSP map.odin: timeout; navigation deadline reached; read{}]\n" ++
        "  [navigation timeout: unknown]\n";
    const timed_out = timeout ++ tail;
    try std.testing.expectEqualStrings(try stable(arena, confirmed), try stable(arena, timed_out));
    try std.testing.expectEqualStrings(try stable(arena, timed_out), head ++ tail);
    const edited = timeout ++
        "map.odin (2 lines) odin\n  2-2 struct Beta\n[end of selected rows]\n";
    try std.testing.expect(!std.mem.eql(
        u8,
        try stable(arena, edited),
        try stable(arena, timed_out),
    ));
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
