//! Inspection of a completed layout. A capture owns the JSON in declaration order and
//! indexes its nodes by id. No command (or visible pixels) is needed to find a node.

const std = @import("std");
const Context = @import("context.zig").Context;
const Id = @import("id.zig").Id;
const Span = @import("event.zig").Span;
const Writer = std.Io.Writer;
const Index = std.array_hash_map.Auto(Id, Span);

pub const CAPTURE_BYTES_MAX = 16 << 20;
pub const Error = error{ OutOfMemory, CaptureFull };

/// The JSON uses fixed-width hexadecimal ids so a JSON reader never rounds a u64.
fn write_tree(ctx: *const Context, w: *Writer, index: ?*Index, profile: bool) Writer.Error!void {
    std.debug.assert(!ctx.in_frame);
    const clay = @import("clay.zig");
    const previous = if (ctx.options.backend == .clay) clay.Clay_GetCurrentContext() else null;
    if (ctx.options.backend == .clay) clay.Clay_SetCurrentContext(ctx.clay_context);
    defer if (ctx.options.backend == .clay) clay.Clay_SetCurrentContext(previous);
    try w.print("{{\"duplicate_ids\":{d},\"elements\":[", .{ctx.duplicate_ids});
    for (ctx.data.items, 0..) |*data, i| {
        if (i != 0) try w.writeByte(',');
        const start = w.end;
        const decl = ctx.ids.getPtr(data.id).?;
        var id_bytes: [16]u8 = undefined;
        var parent_bytes: [16]u8 = undefined;
        const states = data.states;
        try std.json.Stringify.value(.{
            .id = hex_id(data.id, &id_bytes),
            .parent = if (decl.parent == .none) null else hex_id(decl.parent, &parent_bytes),
            .source = decl.source,
            .box = ctx.box_of(data.id),
            .layer = decl.layer,
            .role = data.semantic,
            .label = ctx.event_text(data.label),
            .tag = ctx.event_text(data.tag),
            .state = .{
                .focused = ctx.focus == data.id,
                .captured = ctx.capture == data.id,
                .hover = states.hover,
                .active = states.active,
                .on = states.on,
                .focus_look = states.focus,
                .disabled = states.disabled,
            },
        }, .{}, w);
        // Only a fixed writer has an index. Its buffered offsets are absolute.
        if (index) |rows| rows.putAssumeCapacityNoClobber(data.id, .{
            .start = @intCast(start),
            .len = @intCast(w.end - start),
        });
    }
    try w.writeByte(']');
    if (profile and ctx.build_zones.len > 0) {
        try w.print(",\"build_zones\":{f},\"zones_dropped\":{d}", .{
            std.json.fmt(ctx.build_zones.rows(), .{}), ctx.build_zones.dropped,
        });
    }
    try w.writeByte('}');
}

fn hex_id(id: Id, buffer: *[16]u8) []const u8 {
    return std.mem.print(buffer, "{x:0>16}", .{@backingInt(id)}) catch unreachable;
}

/// Hash the canonical tree, not frame indices, clocks, pointers or uninitialized bytes.
pub fn snapshot_hash(ctx: *const Context) u64 {
    var buffer: [1024]u8 = undefined;
    var stream: Writer.Hashing(std.hash.Wyhash) = .initHasher(.init(0), &buffer);
    write_tree(ctx, &stream.writer, null, false) catch unreachable; // Infallible hash sink.
    stream.writer.flush() catch unreachable;
    return stream.hasher.final();
}

pub const Capture = struct {
    json: []const u8,
    index: Index,

    /// Take after `end`, before another frame begins. Later frames cannot change the copy.
    pub fn take(gpa: std.mem.Allocator, ctx: *const Context) Error!Capture {
        var buffer: [1024]u8 = undefined;
        var count: Writer.Discarding = .init(&buffer);
        write_tree(ctx, &count.writer, null, true) catch unreachable;
        if (count.fullCount() > CAPTURE_BYTES_MAX) return error.CaptureFull;
        const bytes = try gpa.alloc(u8, @intCast(count.fullCount()));
        errdefer gpa.free(bytes);
        var index: Index = .empty;
        errdefer index.deinit(gpa);
        try index.ensureTotalCapacity(gpa, ctx.data.items.len);
        var writer: Writer = .fixed(bytes);
        write_tree(ctx, &writer, &index, true) catch unreachable; // Counted the same tree above.
        std.debug.assert(writer.end == bytes.len);
        return .{ .json = bytes, .index = index };
    }

    pub fn deinit(capture: *Capture, gpa: std.mem.Allocator) void {
        capture.index.deinit(gpa);
        gpa.free(capture.json);
        capture.* = undefined;
    }

    pub fn node(capture: *const Capture, id: Id) ?[]const u8 {
        const span = capture.index.get(id) orelse return null;
        return capture.json[span.start..][0..span.len];
    }
};

const Change = enum { added, removed, changed, moved };

/// Emit one JSON line per changed node. Compare by stable id. Additions and removals do
/// not count as moves of their surviving neighbors. A content change includes the new node.
pub fn diff(before: *const Capture, after: *const Capture, w: *Writer) Writer.Error!void {
    const old = before.index.keys();
    for (old) |id| {
        if (!after.index.contains(id)) try write_change(w, .removed, before.node(id).?);
    }
    var next: usize = 0;
    for (after.index.keys()) |id| {
        const current = after.node(id).?;
        const previous = before.node(id) orelse {
            try write_change(w, .added, current);
            continue;
        };
        while (next < old.len and !after.index.contains(old[next])) next += 1;
        if (old[next] != id) try write_change(w, .moved, current);
        next += 1;
        if (!std.mem.eql(u8, previous, current)) try write_change(w, .changed, current);
    }
}

fn write_change(w: *Writer, kind: Change, json: []const u8) Writer.Error!void {
    try w.print("{{\"kind\":\"{t}\",\"node\":{s}}}\n", .{ kind, json });
}
