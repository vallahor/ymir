const std = @import("std");
const capture = @import("capture.zig");
const context = @import("context.zig");
const command = @import("command.zig");
const event = @import("event.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const Gallery = @import("gallery.zig").Gallery;
const Layer = @import("layer.zig").Layer;
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Fields = struct {
    id: []const u8,
    parent: ?[]const u8,
    layer: Layer,
    box: metrics.Rect,
    source: struct { file: []const u8, line: u32, column: u32 },
    tag: []const u8,
    role: command.Semantic,
    label: []const u8,
};

fn inspect(frame_metrics: metrics.Metrics) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    var gallery: Gallery = .{};
    _ = try t.settle(ctx, &gallery);
    try t.click_tag(ctx, "menu");
    _ = try t.settle(ctx, &gallery);
    try t.click_tag(ctx, "inspect");
    _ = try t.settle(ctx, &gallery);
    const card = ctx.find_tag("inspection").?;
    const count = ctx.find_tag("count").?;
    var before = try capture.Capture.take(gpa, ctx);
    defer before.deinit(gpa);
    const first_hash = t.snapshot_hash(ctx);
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, before.json), first_hash);
    _ = try t.settle(ctx, &gallery);
    try std.testing.expectEqual(first_hash, t.snapshot_hash(ctx));
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const leaf = try std.json.parseFromSlice(Fields, gpa, before.node(count).?, opts);
    defer leaf.deinit();
    const group = try std.json.parseFromSlice(Fields, gpa, before.node(card).?, opts);
    defer group.deinit();
    try std.testing.expectEqualStrings(group.value.id, leaf.value.parent.?);
    try std.testing.expectEqual(Layer.modal, group.value.layer);
    try std.testing.expectEqual(Layer.modal, leaf.value.layer);
    try std.testing.expectEqualStrings("count", leaf.value.tag);
    try std.testing.expectEqual(command.Semantic.text, leaf.value.role);
    try std.testing.expectEqual(command.Semantic.group, group.value.role);
    try std.testing.expectEqualStrings("Inspection", group.value.label);
    try std.testing.expect(std.mem.endsWith(u8, leaf.value.source.file, "gallery.zig"));
    try std.testing.expect(leaf.value.source.line > 0);
    try std.testing.expect(leaf.value.source.column > 0);
    try std.testing.expect(leaf.value.box.width > 0);
    try std.testing.expect(leaf.value.box.height > 0);
    try t.move_to(ctx, "count");
    _ = try t.settle(ctx, &gallery);
    try std.testing.expectEqual(leaf.value.box.center(), ctx.pointer);
    try std.testing.expectError(error.TagNotFound, t.move_to(ctx, "missing"));
    try t.click_tag(ctx, "increment");
    _ = try t.settle(ctx, &gallery);
    try std.testing.expect(first_hash != t.snapshot_hash(ctx));
    var after = try capture.Capture.take(gpa, ctx);
    defer after.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try capture.diff(&before, &after, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"label\":\"Count: 1\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"focused\":true") != null);
    try std.testing.expect(std.mem.find(u8, before.node(count).?, "Count: 0") != null);
    out.clearRetainingCapacity();
    try capture.diff(&after, &after, &out.writer);
    try std.testing.expectEqualStrings("", out.written());
}

test "ymui inspection: capture, snapshot hash, move to a text tag and click in cells" {
    try inspect(.cells(64, 32));
}

test "ymui inspection: capture, snapshot hash, move to a text tag and click in pixels" {
    try inspect(.pixels(.{ .width = 720, .height = 560 }, 1));
}

const Rows = struct {
    order: [3]u8,

    pub fn run(rows: Rows, ctx: *context.Context) context.Error!void {
        for (rows.order) |key| {
            // Empty, transparent boxes produce no paint commands.
            _ = try element.box_begin(ctx, @src(), .{ .key = .{ .number = key } });
            element.box_end(ctx);
        }
    }
};

test "ymui inspection: diff counts added, removed and reordered unpainted nodes" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 10));
    defer t.deinit();
    _ = try t.settle(ctx, Rows{ .order = .{ 1, 2, 3 } });
    var before = try capture.Capture.take(gpa, ctx);
    defer before.deinit(gpa);
    _ = try t.settle(ctx, Rows{ .order = .{ 3, 4, 1 } });
    var after = try capture.Capture.take(gpa, ctx);
    defer after.deinit(gpa);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try capture.diff(&before, &after, &out.writer);
    const changes = out.written();
    try std.testing.expectEqual(1, std.mem.count(u8, changes, "\"kind\":\"added\""));
    try std.testing.expectEqual(1, std.mem.count(u8, changes, "\"kind\":\"removed\""));
    try std.testing.expectEqual(2, std.mem.count(u8, changes, "\"kind\":\"moved\""));
}

const Measured = struct {
    pub fn run(_: Measured, ctx: *context.Context) context.Error!void {
        for (0..3) |_| {
            const start = ctx.zone_begin(@src());
            defer ctx.zone_end(start);
        }
    }
};

test "ymui inspection: build zones group calls by source for one frame only" {
    const ctx = try context.Context.create(gpa, .{ .zone_io = std.testing.io });
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(40, 10));
    defer t.deinit();
    for (0..2) |_| {
        _ = try t.settle(ctx, Measured{});
        try std.testing.expectEqual(1, ctx.build_zones.len);
        const sample = ctx.build_zones.rows()[0];
        try std.testing.expectEqual(3, sample.calls);
        try std.testing.expect(std.mem.endsWith(u8, sample.source.file, "capture_test.zig"));
    }
    var measured = try capture.Capture.take(gpa, ctx);
    defer measured.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, measured.json, "\"build_zones\":[{") != null);
    const tree = t.snapshot_hash(ctx);
    ctx.options.zone_io = null;
    _ = try t.settle(ctx, Measured{});
    try std.testing.expectEqual(0, ctx.build_zones.len);
    try std.testing.expectEqual(tree, t.snapshot_hash(ctx));
}

test "ymui inspection: write text sends one key per scalar; press key preserves modifiers" {
    var t: Testing = .init(gpa, .cells(40, 10));
    defer t.deinit();
    try t.write_text("é🦎");
    try t.press_key(.left, .{ .shift = true });
    try std.testing.expectError(error.InvalidUtf8, t.write_text("\xff"));
    const events = t.events();
    try std.testing.expectEqual(3, events.events.items.len);
    try std.testing.expectEqualStrings("é", events.text(events.events.items[0].data.key.text));
    try std.testing.expectEqualStrings("🦎", events.text(events.events.items[1].data.key.text));
    const left = events.events.items[2].data.key;
    try std.testing.expectEqual(event.KeyCode.left, left.code);
    try std.testing.expect(left.mods.shift);
}

test "ymui inspection: a full event list cannot leave half a click or a partial edit" {
    var t: Testing = .init(gpa, .cells(40, 10));
    defer t.deinit();
    const before = event.EventList.events_max - 1;
    for (0..before) |_| try t.press_key(.left, .{});
    try std.testing.expectError(error.EventListFull, t.click(.{ .x = 1, .y = 1 }));
    try std.testing.expectEqual(before, t.events().events.items.len);
    try std.testing.expectError(error.EventListFull, t.write_text("xy"));
    try std.testing.expectEqual(before, t.events().events.items.len);
    try std.testing.expectEqual(0, t.events().bytes.items.len);
}
