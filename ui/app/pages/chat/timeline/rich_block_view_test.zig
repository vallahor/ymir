//! Record rich reply fences through the measured timeline in both display units.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const timeline_view = @import("timeline_view.zig");
const rich_view = @import("rich_block_view.zig");
const rich_block = @import("rich_block.zig");
const Timeline = ymir_client.timeline.Timeline;
const Context = titan.Context;
const Testing = titan.testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const METRICS = [_]titan.Metrics{ .cells(72, 24), .pixels(.{ .width = 640, .height = 480 }, 1) };
const CHART =
    \\```chart
    \\{"type":"line","title":"Latency","series":[{"name":"p50","points":[[0,1],[1,5],[2,3]]}]}
    \\```
;

const Screen = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    timeline: Timeline = .init(gpa),
    view: timeline_view.View = .{},
    select: bool = false,

    fn load(screen: *Screen, body: []const u8, status: enum { running, completed }) !void {
        const arena = screen.arena.allocator();
        const json = try arena.print(
            "{{\"snapshot_seq\":1," ++
                "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
                "\"items\":[{{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"{t}\"," ++
                "\"data\":{{\"text\":{f}}}}}]}}",
            .{ status, std.json.fmt(body, .{}) },
        );
        const snapshot = try std.json.parseFromSliceLeaky(
            ymir_client.wire.Snapshot,
            arena,
            json,
            .{ .ignore_unknown_fields = true },
        );
        try screen.timeline.load(arena, snapshot);
    }

    fn delta(screen: *Screen, offset: usize, suffix: []const u8) !void {
        const arena = screen.arena.allocator();
        const json = try arena.print(
            "{{\"session\":\"s\",\"type\":\"item.delta\"," ++
                "\"data\":{{\"item\":\"a\",\"field\":\"text\"," ++
                "\"offset\":{d},\"text\":{f}}}}}",
            .{ offset, std.json.fmt(suffix, .{}) },
        );
        const event = try std.json.parseFromSliceLeaky(ymir_client.wire.Event, arena, json, .{});
        try equal(.applied, try screen.timeline.apply(arena, event));
    }

    fn deinit(screen: *Screen) void {
        screen.view.deinit(gpa);
        screen.timeline.deinit();
        screen.arena.deinit();
    }

    fn load_prompt_and_reply(screen: *Screen, prompt: []const u8, body: []const u8) !void {
        const arena = screen.arena.allocator();
        const json = try arena.print(
            "{{\"snapshot_seq\":2," ++
                "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":2}}," ++
                "\"items\":[" ++
                "{{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":{f}}}}}," ++
                "{{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":{f}}}}}]}}",
            .{ std.json.fmt(prompt, .{}), std.json.fmt(body, .{}) },
        );
        const snapshot = try std.json.parseFromSliceLeaky(
            ymir_client.wire.Snapshot,
            arena,
            json,
            .{ .ignore_unknown_fields = true },
        );
        try screen.timeline.load(arena, snapshot);
    }

    pub fn run(screen: *Screen, ctx: *Context) !void {
        if (screen.select and !screen.view.ctx_menu.open) try screen.view.selection.input(
            ctx,
            screen.view.selection_sources(&screen.timeline),
            screen.view.last_list,
            &screen.view.cursor,
            &screen.view.cursor_pointed,
            true,
        );
        try timeline_view.draw(&screen.view, gpa, &screen.timeline, ctx, .{
            .lines = 24,
            .focused = false,
            .open = true,
            .width = ctx.metrics.size.width,
        });
    }
};

fn box_of(ctx: *const Context, tag: []const u8) !titan.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

fn has(output: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, output, needle) != null;
}

fn expect_block(
    info: rich_block.Info,
    body: []const u8,
    tag: []const u8,
    needle: []const u8,
) !void {
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load(body, .completed);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        try expect(has(testing.recorded(), needle));
        const box = try box_of(ctx, "rich_block");
        try expect(box.width <= metrics.size.width and box.width > metrics.size.width / 2);
        try equal(rich_view.height(ctx, box.width, info), box.height);
        try expect((try box_of(ctx, tag)).width > 0);
        try equal(1, screen.view.rich_cache.parses);
        _ = try titan.renderer.run_frame(ctx, &testing, &screen);
        try equal(1, screen.view.rich_cache.parses);
        try equal(box, try box_of(ctx, "rich_block"));
    }
}

test "rich_block_view: record a chart in cells and pixels" {
    try expect_block(.chart, CHART, "rich_chart", "Latency");
}

test "rich_block_view: record a plot in cells and pixels" {
    try expect_block(
        .plot,
        "```plot\n{\"y\":{\"label\":\"Distance\"},\"marks\":[" ++
            "{\"type\":\"line\",\"data\":[[0,1],[2,3],[4,2]]}]}\n```",
        "rich_plot",
        "Distance",
    );
}

test "rich_block_view: record a table in cells and pixels" {
    try expect_block(.table, "```table\nCity,Count\nPerth,12\nOslo,9\n```", "rich_table", "Perth");
}

test "rich_block_view: a failure shows the fence and one muted diagnostic" {
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load("```chart\n{\"type\":\"line\" \"series\":[]}\n```", .completed);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        const output = testing.recorded();
        const detail = "chart: line 1, column 16: expected ','";
        const at = std.mem.find(u8, output, detail) orelse return error.MissingDiagnostic;
        try expect(!has(output[at + detail.len ..], detail));
        try expect(has(output[0..at], "series"));
        try expect(ctx.find_tag("rich_block") == null);
        try equal(1, screen.view.rich_cache.parses);
    }
}

test "rich_block_view: off keeps all three fences as code without parsing" {
    const source = CHART ++ "\n```plot\n{\"marks\":[]}\n```\n```table\nCity,Count\nPerth,12\n```";
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        screen.view.chat_rich_blocks = false;
        try screen.load(source, .completed);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        const output = testing.recorded();
        for ([_][]const u8{ "series", "marks", "City,Count" }) |needle| {
            try expect(has(output, needle));
        }
        try expect(ctx.find_tag("rich_block") == null);
        try equal(0, screen.view.rich_cache.parses);
        screen.view.chat_rich_blocks = true;
        _ = try testing.settle(ctx, &screen);
        try equal(3, screen.view.rich_cache.parses);
    }
}

test "rich_block_view: parse only when the streamed fence closes and reuse on the next frame" {
    const open = CHART[0 .. CHART.len - 3];
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load(open, .running);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        try expect(has(testing.recorded(), "series"));
        try expect(ctx.find_tag("rich_block") == null);
        try equal(0, screen.view.rich_cache.parses);
        try screen.delta(open.len, "```");
        _ = try testing.settle(ctx, &screen);
        try expect(ctx.find_tag("rich_chart") != null);
        try expect(!has(testing.recorded(), "series"));
        try equal(1, screen.view.rich_cache.parses);
        const box = try box_of(ctx, "rich_block");
        _ = try titan.renderer.run_frame(ctx, &testing, &screen);
        try equal(1, screen.view.rich_cache.parses);
        try equal(box, try box_of(ctx, "rich_block"));
        try screen.delta(CHART.len, "\nSome more text");
        _ = try testing.settle(ctx, &screen);
        try equal(2, screen.view.rich_cache.parses);
    }
}

test "rich_block_view: Copy keeps the fence source bytes" {
    const source = "City,Count\r\nPerth,12";
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load("```table\r\n" ++ source ++ "\r\n```", .completed);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        try expect(ctx.find_tag("copy_rich_block") == null);
        try testing.move_to(ctx, "rich_block");
        _ = try testing.settle(ctx, &screen);
        try testing.click_tag(ctx, "copy_rich_block");
        _ = try testing.settle(ctx, &screen);
        try std.testing.expectEqualStrings(source, testing.clipboard_text());
    }
}

test "rich_block_view: Export PNG asks once with the block size and source" {
    const source = "City,Count\nPerth,12";
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load("```table\n" ++ source ++ "\n```", .completed);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        try testing.move_to(ctx, "rich_block");
        _ = try testing.settle(ctx, &screen);
        try expect(ctx.find_tag("export_rich_block") == null);
        screen.view.rich_export_enabled = true;
        _ = try testing.settle(ctx, &screen);
        if (metrics.unit == .cell) {
            try expect(ctx.find_tag("export_rich_block") == null);
            continue;
        }
        try testing.click_tag(ctx, "export_rich_block");
        const frame = try titan.renderer.run_frame(ctx, &testing, &screen);
        const request = screen.view.take_rich_export().?;
        try equal(.table, request.info);
        try std.testing.expectEqualStrings(source, frame.bytes(request.source));
        const box = try box_of(ctx, "rich_block");
        try equal(box.width, request.size.width);
        try equal(box.height, request.size.height);
        try equal(null, screen.view.take_rich_export());
    }
}

test "rich_block_view: wheel scrolls the table body without moving the timeline" {
    const source = "```table\nName\nrow 1\nrow 2\nrow 3\nrow 4\nrow 5\nrow 6\n" ++
        "row 7\nrow 8\nrow 9\nrow 10\nrow 11\n```";
    for (METRICS) |metrics| {
        var screen: Screen = .{};
        defer screen.deinit();
        try screen.load(source, .completed);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, metrics);
        defer testing.deinit();
        _ = try testing.settle(ctx, &screen);
        try expect(has(testing.recorded(), "row 1\""));
        try expect(!has(testing.recorded(), "row 11"));
        const box = try box_of(ctx, "rich_block");
        try testing.push(.{ .wheel = .{
            .position = (try box_of(ctx, "rich_table")).center(),
            .delta = .{ .x = 0, .y = 3 },
        } });
        _ = try testing.settle(ctx, &screen);
        try expect(has(testing.recorded(), "row 11"));
        try expect(!has(testing.recorded(), "row 1\""));
        try equal(box, try box_of(ctx, "rich_block"));
    }
}

test "rich_block_view: chart hover shows each series at the selected x" {
    const source =
        \\```chart
        \\{"type":"line","series":[{"name":"First","points":[[0,1],[50,11],[100,2]]},
        \\{"name":"Second","points":[[0,3],[50,22],[100,4]]}]}
        \\```
    ;
    try expect_chart_tip(source, &.{ "First: 11", "Second: 22" });
}

test "rich_block_view: pie hover shows its name, value, and percentage" {
    const source =
        \\```chart
        \\{"type":"pie","series":[{"points":[["All",8]]}]}
        \\```
    ;
    try expect_chart_tip(source, &.{"All: 8 (100.0%)"});
}

fn expect_chart_tip(source: []const u8, needles: []const []const u8) !void {
    var screen: Screen = .{};
    defer screen.deinit();
    try screen.load(source, .completed);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, METRICS[1]);
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    try testing.move_to(ctx, "rich_chart");
    _ = try testing.settle(ctx, &screen);
    testing.clock_ms += 600;
    _ = try testing.settle(ctx, &screen);
    for (needles) |needle| {
        errdefer std.debug.print("Expected tooltip {s} in:\n{s}", .{ needle, testing.recorded() });
        try expect(has(testing.recorded(), needle));
    }
}

test "rich_block_view: Ctrl and wheel zoom the chart and a double click resets it" {
    const source = "```chart\n" ++
        "{\"type\":\"line\",\"series\":[{\"points\":[[0,0],[50,50],[100,0]]}]}\n```";
    var screen: Screen = .{};
    defer screen.deinit();
    try screen.load(source, .completed);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, METRICS[1]);
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    try expect(has(testing.recorded(), "\"100\""));
    const point = (try box_of(ctx, "rich_chart")).center();
    try testing.push(.{ .wheel = .{
        .position = point,
        .delta = .{ .x = 0, .y = -3 },
        .mods = .{ .ctrl = true },
    } });
    _ = try testing.settle(ctx, &screen);
    try expect(!has(testing.recorded(), "\"100\""));
    try testing.push(.{ .mouse = .{
        .position = point,
        .button = .left,
        .action = .press,
        .clicks = 2,
    } });
    _ = try testing.settle(ctx, &screen);
    try expect(has(testing.recorded(), "\"100\""));
}

test "rich_block_view: export name uses the first free number for its session" {
    var buffer: [rich_view.EXPORT_NAME_BYTES_MAX]u8 = undefined;
    const names = &.{ "s-4.png", "s-1.png", "s-02.png", "x-2.png", "s-2.txt", "s-2_0.png" };
    const name = try rich_view.next_export_name("s", names, &buffer);
    try std.testing.expectEqualStrings("s-2.png", name);
    const invalid = rich_view.next_export_name("../s", names, &buffer);
    try std.testing.expectError(error.InvalidSession, invalid);
}

test "rich_block_view: export name uses 9999 and then reports the limit" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = try arena.alloc([]const u8, rich_view.EXPORT_NUMBER_MAX);
    for (names, 1..) |*name, index| name.* = try arena.print("s-{d}.png", .{index});
    var buffer: [rich_view.EXPORT_NAME_BYTES_MAX]u8 = undefined;
    const last = try rich_view.next_export_name("s", names[0 .. names.len - 1], &buffer);
    try std.testing.expectEqualStrings("s-9999.png", last);
    try std.testing.expectError(error.ExportsFull, rich_view.next_export_name("s", names, &buffer));
}

test "rich_block_view: timeline selection does not steal Export PNG or Copy clicks" {
    var screen: Screen = .{ .select = true };
    defer screen.deinit();
    try screen.load_prompt_and_reply("Show the latency chart", CHART);
    screen.view.rich_export_enabled = true;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    try testing.move_to(ctx, "rich_block");
    _ = try testing.settle(ctx, &screen);
    try testing.click_tag(ctx, "export_rich_block");
    _ = try titan.renderer.run_frame(ctx, &testing, &screen);
    const request = screen.view.take_rich_export();
    try expect(request != null);
    try equal(.chart, request.?.info);
    try equal(null, screen.view.selection.anchor);
    try testing.click_tag(ctx, "copy_rich_block");
    _ = try testing.settle(ctx, &screen);
    try expect(has(testing.clipboard_text(), "\"Latency\""));
    try equal(null, screen.view.selection.anchor);
}

test "rich_block_view: sticky_copy_offset clamps for un-scrolled, mid-scrolled, and near-bottom" {
    // Un-scrolled: block top inside viewport -> offset 0.
    try equal(@as(f32, 0), rich_view.sticky_copy_offset(100, 400, 0, 300, 24));
    // Mid-scrolled: block top above viewport -> sticks to viewport top.
    try equal(@as(f32, 120), rich_view.sticky_copy_offset(-120, 400, 0, 300, 24));
    // Non-zero viewport top: sticks to viewport_top.
    try equal(@as(f32, 30), rich_view.sticky_copy_offset(20, 400, 50, 350, 24));
    // Near-bottom: clamped to block_height - button_height so it never spills outside the block.
    try equal(@as(f32, 376), rich_view.sticky_copy_offset(-390, 400, 0, 300, 24));
    // Block shorter than or equal to button: always 0.
    try equal(@as(f32, 0), rich_view.sticky_copy_offset(-50, 20, 0, 300, 24));
}
test "rich_block_view: sticky Copy button stays inside visible viewport when scrolled" {
    var screen: Screen = .{};
    defer screen.deinit();
    const body = CHART ++
        "\n\nLine 1\n\nLine 2\n\nLine 3\n\nLine 4\n\nLine 5" ++
        "\n\nLine 6\n\nLine 7\n\nLine 8\n\nLine 9\n\nLine 10";
    try screen.load(body, .completed);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    // Use a short viewport so the chart block extends past the top when scrolled.
    var testing: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 220 }, 1));
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    // Timeline starts at the tail; scroll up toward the chart so its top edge is above 0
    // while its lower slice stays visible inside [0, 220].
    var scrolled = false;
    var step: usize = 0;
    while (step < 12) : (step += 1) {
        const card = box_of(ctx, "rich_block") catch null;
        if (card) |box| {
            if (box.y < -10 and box.y + box.height > 60) {
                scrolled = true;
                break;
            }
        }
        try testing.push(.{ .wheel = .{
            .position = .{ .x = 320, .y = 110 },
            .delta = .{ .x = 0, .y = 2 },
        } });
        _ = try testing.settle(ctx, &screen);
    }
    try expect(scrolled);
    const card_after = try box_of(ctx, "rich_block");
    try expect(card_after.y < 0);
    try expect(card_after.y + card_after.height > 0);
    // Hover the visible slice of the rich block so the sticky Copy button renders.
    const hover_y = @max(card_after.y, 0) + 20;
    try testing.push(.{ .motion = .{
        .position = .{ .x = card_after.x + 20, .y = hover_y },
    } });
    _ = try testing.settle(ctx, &screen);
    const copy_box = try box_of(ctx, "copy_rich_block");
    try expect(copy_box.y > card_after.y);
    try expect(copy_box.y >= 0);
    try expect(copy_box.y + copy_box.height <= 220);
    try expect(copy_box.y + copy_box.height <= card_after.y + card_after.height);
}
