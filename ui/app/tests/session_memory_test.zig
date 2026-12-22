//! A session switch frees the large buffers of the session it leaves: a large session opened
//! once does not keep its rows, text and laid-out lines for the small session after it.
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const app_file = @import("../app.zig");
const timeline_view = @import("../pages/chat/timeline/timeline_view.zig");
const App = app_file.App;
const testing = std.testing;
const gpa = testing.allocator;

/// Enough rows and laid-out lines to pass every capacity a switch keeps.
const LARGE_ITEMS = 2 * App.TIMELINE_ROWS_KEPT;

fn write_snapshot(w: *std.Io.Writer, id: []const u8, items: u32) !void {
    try w.print("{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"{s}\",\"status\":\"idle\"," ++
        "\"last_seq\":{d}}},\"items\":[", .{ items, id, items });
    for (0..items) |i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{{\"id\":\"i_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"", .{i});
        for (0..6) |part| {
            try w.print("Part {d} of answer {d}: the parser reads the next byte and stops " ++
                "at the end of the line.\\n\\n", .{ part, i });
        }
        try w.writeAll("\"}}");
    }
    try w.writeAll("]}");
}

fn open(app: *App, scratch: std.mem.Allocator, id: []const u8, items: u32) !void {
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try write_snapshot(&json.writer, id, items);
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const bytes = json.written();
    const snapshot = try std.json.parseFromSliceLeaky(client.wire.Snapshot, scratch, bytes, options);
    try app.load_current(scratch, id, &snapshot, .existing);
}

test "session memory: a switch to a small session frees the large session's rows and lines" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 700 }, 1));
    defer renderer.deinit();
    try app.set_sessions(&.{
        .{ .id = "large", .status = .idle },
        .{ .id = "small", .status = .idle },
    });

    try open(&app, arena.allocator(), "large", LARGE_ITEMS);
    _ = try renderer.settle(ctx, &app);
    try testing.expect(app.timeline.rows.capacity > App.TIMELINE_ROWS_KEPT);
    try testing.expect(app.timeline.store.capacity > App.TIMELINE_STORE_BYTES_KEPT);
    try testing.expect(app.view.cached.capacity > timeline_view.VIEW_LINES_KEPT);

    try open(&app, arena.allocator(), "small", 4);
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(4, app.timeline.row_count());
    try testing.expect(app.timeline.rows.capacity <= App.TIMELINE_ROWS_KEPT);
    try testing.expect(app.timeline.store.capacity <= App.TIMELINE_STORE_BYTES_KEPT);
    try testing.expect(app.view.cached.capacity <= timeline_view.VIEW_LINES_KEPT);
    try testing.expect(app.view.rows.capacity <= timeline_view.VIEW_ROWS_KEPT);
    try testing.expect(app.view.line_starts.capacity <= timeline_view.VIEW_ROWS_KEPT);

    // A switch back to the large session lays it out again in full.
    try open(&app, arena.allocator(), "large", LARGE_ITEMS);
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(LARGE_ITEMS, app.timeline.row_count());
}
