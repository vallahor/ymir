//! Session cost in the status row after a read, an event, and a session switch.

const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const App = @import("../../app.zig").App;
const Status = @import("status.zig").Status;
const link = @import("../../services/link.zig");

const testing = std.testing;
const gpa = testing.allocator;
const metrics = [_]titan.Metrics{
    .cells(100, 20),
    .pixels(.{ .width = 900, .height = 500 }, 1),
};

fn expect_cost(app: *App, expected: ?[]const u8) !void {
    for (metrics) |size| {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var renderer: titan.testing.Testing = .init(gpa, size);
        defer renderer.deinit();
        _ = try renderer.settle(ctx, app);
        for ([_][]const u8{ "timeline", "prompt_card", "composer_footer", "status" }) |tag| {
            const id = ctx.find_tag(tag) orelse return error.MissingRegion;
            const box = ctx.box_of(id) orelse return error.MissingBox;
            try testing.expect(box.width > 0);
            try testing.expect(box.height > 0);
        }
        const record = renderer.recorded();
        if (expected) |label| {
            try testing.expect(std.mem.find(u8, record, label) != null);
        } else {
            try testing.expect(std.mem.findScalar(u8, record, '$') == null);
        }
    }
}

fn read_stats(app: *App, comptime fields: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"session\":{\"id\":\"a\",\"status\":\"idle\",\"last_seq\":0}" ++ fields ++ "}";
    const result = try std.json.parseFromSliceLeaky(
        wire.SessionReadResult,
        arena.allocator(),
        json,
        .{ .ignore_unknown_fields = true },
    );
    app.status.set_stats(result.stats);
}

fn update(app: *App, comptime id: []const u8, comptime data: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const json = "{\"session\":\"" ++ id ++ "\",\"type\":\"stats.updated\",\"data\":" ++
        data ++ "}";
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), json, .{});
    _ = try link.apply(app, arena.allocator(), .{ .event = event });
}

test "status cost: no label before stats, without cost or with unpriced calls" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try expect_cost(&app, null);
    try read_stats(&app, "");
    try expect_cost(&app, null);
    try read_stats(&app, ",\"stats\":{\"tokens\":5}");
    try expect_cost(&app, null);
    try read_stats(&app, ",\"stats\":{\"cost\":0}");
    try expect_cost(&app, null);
    try read_stats(&app, ",\"stats\":{\"cost\":0,\"cost_accounting\":{\"unknown\":1}}");
    try expect_cost(&app, null);
    try update(&app, "a", "{\"context_window\":4096}");
    try expect_cost(&app, null);
}

test "status cost: a priced zero in session stats and an explicit zero update show two decimals" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try read_stats(&app, ",\"stats\":{\"cost\":0,\"cost_accounting\":{\"unknown\":0}}");
    try expect_cost(&app, "\"$0.00\"");
    try update(&app, "a", "{\"cost\":2}");
    try expect_cost(&app, "\"$2.00\"");
    try update(&app, "a", "{\"cost\":0}");
    try expect_cost(&app, "\"$0.00\"");
}

test "status cost: positive session stats round to cents" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try read_stats(&app, ",\"stats\":{\"cost\":1.236}");
    try expect_cost(&app, "\"$1.24\"");
}

test "status cost: switching sessions clears the price and ignores late updates" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try update(&app, "a", "{\"cost\":3.5}");
    try expect_cost(&app, "\"$3.50\"");
    try app.set_current("b");
    try expect_cost(&app, null);
    try update(&app, "a", "{\"cost\":9}");
    try expect_cost(&app, null);
}

const FormatScreen = struct {
    status: Status = .{},
    format: []const u8,
    running: bool = false,
    action: Status.Action = .none,
    /// Room above the row, for a card that opens upward.
    top: f32 = 0,
    width: f32 = 600,

    pub fn run(
        screen: *FormatScreen,
        ctx: *titan.Context,
    ) @import("../../pages/usage/usage_view.zig").Error!void {
        _ = try titan.column_begin(ctx, @src(), .{});
        defer titan.column_end(ctx);
        _ = try titan.box_begin(ctx, @src(), .{ .height = .{ .fixed = screen.top } });
        titan.box_end(ctx);
        const action = try screen.status.draw_format(
            ctx,
            screen.running,
            null,
            screen.width,
            .empty,
            screen.format,
        );
        if (action != .none) screen.action = action;
    }
};

fn label_box(frame: *const titan.Frame, text: []const u8) !titan.metrics.Rect {
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        if (std.mem.eql(u8, frame.bytes(command.kind.text.text), text)) return command.box;
    }
    return error.MissingLabel;
}

test "status format: the GUI row draws an edited prefix and its live cost" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    var screen: FormatScreen = .{ .format = "fee {cost}" };
    screen.status.set_stats(.{ .cost = 1.25 });
    const frame = try titan.renderer.run_frame(ctx, &renderer, &screen);
    const row = ctx.box_of(screen.status.row_id) orelse return error.MissingBox;
    const prefix = try label_box(&frame, "fee");
    const cost = try label_box(&frame, "$1.25");
    try testing.expect(row.contains(prefix.center()));
    try testing.expect(row.contains(cost.center()));
    try testing.expectEqual(prefix.y, cost.y);
    try testing.expectEqual(prefix.x + prefix.width + 7, cost.x);
    try testing.expectEqual(null, ctx.find_tag("status_more"));

    screen.format = "";
    const fixed = try titan.renderer.run_frame(ctx, &renderer, &screen);
    try testing.expectError(error.MissingLabel, label_box(&fixed, "fee"));
    _ = try label_box(&fixed, "$1.25");
    try testing.expect(ctx.find_tag("status_more") != null);
}

// The user asked for the counts again on 2026-12-03 ("the context data is missing"). pen_ring
// (src/gui/app_ctxmeter.odin:37-44): a 13 px ring, its text 5 px after it, dim under 70 %, warn
// under 90 %, danger above; the {ctx} field (src/gui/app_statusrow.odin:178-179).
// reference: src/gui/app_ctxmeter.odin:30-34 (ctx_text: "42% · 84k/200k")
test "status ctx: the GUI row draws the ring, the percent and the counts" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    for ([_][]const u8{ "", "{ctx} {cost}" }) |format| {
        var screen: FormatScreen = .{ .format = format };
        screen.status.set_stats(.{ .context_window = 100, .context_tokens = 42 });
        const frame = try titan.renderer.run_frame(ctx, &renderer, &screen);
        const percent = try label_box(&frame, "42% · 42/100");
        const ring_id = ctx.find_tag("status_ctx_ring") orelse return error.MissingRegion;
        const ring = ctx.box_of(ring_id) orelse return error.MissingBox;
        try testing.expectEqual(13, ring.width);
        try testing.expectEqual(ring.x + 13 + 5, percent.x);
        const muted = "color=muted \"42% · 42/100\"";
        try testing.expect(std.mem.find(u8, renderer.recorded(), muted) != null);
        screen.status.set_stats(.{ .context_window = 100, .context_tokens = 80 });
        _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
        const warning = "color=warning \"80% · 80/100\"";
        try testing.expect(std.mem.find(u8, renderer.recorded(), warning) != null);
        screen.status.set_stats(.{ .context_window = 100, .context_tokens = 95 });
        _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
        const danger = "color=danger \"95% · 95/100\"";
        try testing.expect(std.mem.find(u8, renderer.recorded(), danger) != null);
    }
}

fn count_of(record: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, record, needle);
}

// ctx_color takes the unrounded percent: 69.6 % is dim and 89.6 % is warn, though the text shows
// "70%" and "90%". No count yet: "–/1k", a dim track only (pct 0 draws no fill).
// reference: src/gui/app_ctxmeter.odin:26-44, src/agent/api_events.odin:707
test "status ctx: the ring and its text take the color of the unrounded percent" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    var screen: FormatScreen = .{ .format = "{ctx}" };
    screen.status.set_stats(.{ .context_window = 1000, .context_tokens = 696 });
    _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
    // The canvas draws from the box of the frame before.
    _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
    var record = renderer.recorded();
    try testing.expect(std.mem.find(u8, record, "color=muted \"70% · 696/1k\"") != null);
    try testing.expectEqual(1, count_of(record, "stroke=border_focus"));
    try testing.expectEqual(1, count_of(record, "stroke=muted"));
    try testing.expectEqual(0, count_of(record, "stroke=warning"));

    screen.status.set_stats(.{ .context_window = 1000, .context_tokens = 896 });
    _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
    // The canvas draws from the box of the frame before.
    _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
    record = renderer.recorded();
    try testing.expect(std.mem.find(u8, record, "color=warning \"90% · 896/1k\"") != null);
    try testing.expectEqual(1, count_of(record, "stroke=warning"));
    try testing.expectEqual(0, count_of(record, "stroke=danger"));

    screen.status.set_stats(.{ .context_window = 1000 });
    _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
    // The canvas draws from the box of the frame before.
    _ = try titan.renderer.run_frame(ctx, &renderer, &screen);
    record = renderer.recorded();
    try testing.expect(std.mem.find(u8, record, "color=muted \"–/1k\"") != null);
    try testing.expectEqual(1, count_of(record, "stroke=border_focus"));
    try testing.expectEqual(0, count_of(record, "stroke=muted"));
}

// reference: src/gui/app_ctxmeter.odin:37-44 (pen_ring always draws ctx_text after the ring) and
// src/gui/app_statusrow.odin:36-46 (pen_part, pen_text: the only cut is the row's end).
// The default format: src/status_fmt/status_fmt.odin:10.
test "status ctx: a narrow row keeps the percent and the counts after the ring" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    for ([_][]const u8{ "", "{ctx} {tokens} {cost} {fill} {more} {fill} {usage}" }) |format| {
        var screen: FormatScreen = .{ .format = format, .width = 200 };
        screen.status.set_stats(.{
            .context_window = 200_000,
            .context_tokens = 84_000,
            .input = 12_000,
            .output = 3_000,
            .cost = 1.25,
        });
        const frame = try titan.renderer.run_frame(ctx, &renderer, &screen);
        const ring_id = ctx.find_tag("status_ctx_ring") orelse return error.MissingRegion;
        const ring = ctx.box_of(ring_id) orelse return error.MissingBox;
        const text = try label_box(&frame, "42% · 84k/200k");
        try testing.expectEqual(ring.x + 13 + 5, text.x);
        try testing.expectError(error.MissingLabel, label_box(&frame, "42%"));
    }
}

// reference: src/gui/app_ctxmeter.odin:46-104 (draw_ctx_popup: 240 px wide, 4 px above the row,
// rows Context, Tokens in, Tokens out, Cache read / write, Cost, then Compact; Compact waits for
// the run) and src/gui/app_statusrow.odin:180-185 (a click on the meter toggles it); strings:
// src/i18n/i18n.odin:1251-1257
// no reference test: git grep -i 'popover' a0301b53d -- 'src/gui/*_test.odin'
// finds no ctx popover test.
// reference: src/gui/app_ctxmeter.odin:30-34 (ctx_text with the window's counts).
test "status ctx: the session row shows the used and window counts" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    var screen: FormatScreen = .{ .format = "" };
    screen.status.set_stats(.{ .context_window = 200_000, .context_tokens = 84_000 });
    const frame = try titan.renderer.run_frame(ctx, &renderer, &screen);
    _ = try label_box(&frame, "42% · 84k/200k");
    screen.status.set_stats(.{ .context_window = 200_000 });
    const unknown = try titan.renderer.run_frame(ctx, &renderer, &screen);
    _ = try label_box(&unknown, "–/200k");
}

test "status ctx: a click on the ring opens the popover with the counts and Compact" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    var screen: FormatScreen = .{ .format = "", .running = true, .top = 300 };
    screen.status.set_stats(.{
        .context_window = 200_000,
        .context_tokens = 84_000,
        .input = 678,
        .output = 1500,
        .cache_read = 2000,
        .cost = 1.37,
    });
    _ = try renderer.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("status_ctx_popover") == null);
    try renderer.click_tag(ctx, "status_ctx");
    _ = try renderer.settle(ctx, &screen);
    const card_id = ctx.find_tag("status_ctx_popover") orelse return error.MissingRegion;
    const card = ctx.box_of(card_id) orelse return error.MissingBox;
    const row = ctx.box_of(screen.status.row_id) orelse return error.MissingBox;
    try testing.expectEqual(240, card.width);
    try testing.expectEqual(row.y - 4, card.y + card.height);
    const texts = [_][]const u8{
        "\"Context\"",
        "\"42% · 84k/200k\"",
        "\"Tokens in\"",
        "\"678\"",
        "\"Tokens out\"",
        "\"1.5k\"",
        "\"Cost\"",
        "\"$1.37\"",
        "\"Cache read / write\"",
        "\"2k / 0\"",
        "\"Compact\"",
    };
    for (texts) |text| {
        if (std.mem.find(u8, renderer.recorded(), text) != null) continue;
        std.debug.print("missing {s} in\n{s}\n", .{ text, renderer.recorded() });
        return error.MissingText;
    }
    // While the run goes on, Compact does nothing.
    try renderer.click_tag(ctx, "status_ctx_compact");
    _ = try renderer.settle(ctx, &screen);
    try testing.expectEqual(.none, screen.action);
    screen.running = false;
    try renderer.click_tag(ctx, "status_ctx_compact");
    _ = try renderer.settle(ctx, &screen);
    try testing.expectEqual(.compact, screen.action);
    try testing.expect(ctx.find_tag("status_ctx_popover") == null);
    // A second click on the ring closes it again.
    try renderer.click_tag(ctx, "status_ctx");
    _ = try renderer.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("status_ctx_popover") != null);
    try renderer.click_tag(ctx, "status_ctx");
    _ = try renderer.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("status_ctx_popover") == null);
    // A press outside the ring and the card closes it.
    try renderer.click_tag(ctx, "status_ctx");
    _ = try renderer.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("status_ctx_popover") != null);
    try renderer.click_tag(ctx, "status_more");
    _ = try renderer.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("status_ctx_popover") == null);
}

// no reference test: the field list (status_format_setting.zig FIELDS) offers {model}.
test "status format: {model} draws the model in force; with none it drops with its separator" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    var screen: FormatScreen = .{ .format = "{model} · {cost}" };
    screen.status.set_stats(.{ .cost = 1.25 });
    const unknown = try titan.renderer.run_frame(ctx, &renderer, &screen);
    try testing.expectError(error.MissingLabel, label_box(&unknown, "{model}"));
    try testing.expectError(error.MissingLabel, label_box(&unknown, "·"));
    _ = try label_box(&unknown, "$1.25");
    const model: wire.Value = .{ .string = "anthropic/claude-sonnet-4-6" };
    screen.status.set_setting(.{ .key = "model", .value = model });
    const frame = try titan.renderer.run_frame(ctx, &renderer, &screen);
    const name = try label_box(&frame, "claude-sonnet-4-6");
    const separator = try label_box(&frame, "·");
    const cost = try label_box(&frame, "$1.25");
    try testing.expect(name.x + name.width < separator.x);
    try testing.expect(separator.x < cost.x);
}

// no reference test: git grep -i 'status_fmt' a0301b53d -- '*_test.odin' finds
// status_fmt_test.odin (parse, collapse, layout); no live field order.
test "status format: the live fields use the configured order" {
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    var screen: FormatScreen = .{ .format = "{usage:wk}|{cost} {tokens} {ctx} {more}" };
    screen.status.set_stats(.{
        .cost = 1.25,
        .input = 32,
        .output = 16,
        .context_window = 100,
        .context_tokens = 42,
    });
    screen.status.usage.enabled = true;
    screen.status.usage.snapshot = .{ .state = .fresh, .count = 1 };
    screen.status.usage.snapshot.?.storage[0] = .{
        .label = .{},
        .name = .wk,
        .data = .{ .quota = .{ .fraction = 0.09 } },
    };
    const frame = try titan.renderer.run_frame(ctx, &renderer, &screen);
    const usage = try label_box(&frame, "9%");
    const cost = try label_box(&frame, "$1.25");
    const totals = try label_box(&frame, "↑32 ↓16");
    const context = try label_box(&frame, "42% · 42/100");
    const more_id = ctx.find_tag("status_more") orelse return error.MissingRegion;
    const more = ctx.box_of(more_id) orelse return error.MissingBox;
    try testing.expect(usage.x + usage.width < cost.x);
    try testing.expect(cost.x < totals.x);
    try testing.expect(totals.x < context.x);
    try testing.expect(context.x < more.x);
}

test "status cost: tree_cost shows total and hover popover breaks down main vs subagents" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try read_stats(
        &app,
        ",\"stats\":{\"cost\":0.40,\"tree_cost\":" ++
            "{\"main\":0.40,\"subagents\":0.85,\"total\":1.25,\"unknown\":0}}",
    );
    try expect_cost(&app, "\"$1.25\"");

    // Hovering the cost slot opens the structured popover card above the status bar.
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
    defer renderer.deinit();
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(@as(?titan.Id, null), ctx.find_tag("status_cost_popover"));

    try renderer.move_to(ctx, "status_cost");
    _ = try renderer.settle(ctx, &app);
    const card_id = ctx.find_tag("status_cost_popover") orelse return error.MissingRegion;
    const card = ctx.box_of(card_id) orelse return error.MissingBox;
    const row = ctx.box_of(app.status.row_id) orelse return error.MissingBox;
    try testing.expect(card.width > 0);
    try testing.expect(card.height > 0);
    try testing.expect(card.y + card.height < row.y);
    try testing.expect(card.x >= 0);
    try testing.expect(card.x + card.width <= metrics[1].size.width);
    try testing.expect(app.status.cost_popover.open);

    const record = renderer.recorded();
    try testing.expect(std.mem.find(u8, record, "\"Session cost\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"$1.25\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"Main session\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"$0.40\"") != null);
    try testing.expect(std.mem.find(u8, record, "\" · 32%\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"Subagents\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"$0.85\"") != null);
    try testing.expect(std.mem.find(u8, record, "\" · 68%\"") != null);
    try testing.expect(std.mem.find(u8, record, "Unpriced calls") == null);

    // Moving onto the open popover card keeps it open.
    try renderer.move_to(ctx, "status_cost_popover");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(ctx.find_tag("status_cost_popover") != null);
    try testing.expect(app.status.cost_popover.open);

    // Live update_stats refreshes total cost and includes unpriced calls note when unknown > 0.
    try renderer.move_to(ctx, "status_cost");
    _ = try renderer.settle(ctx, &app);
    try update(
        &app,
        "a",
        "{\"cost\":0.60,\"tree_cost\":" ++
            "{\"main\":0.60,\"subagents\":1.90,\"total\":2.50,\"unknown\":2}}",
    );
    _ = try renderer.settle(ctx, &app);
    const updated_record = renderer.recorded();
    try testing.expect(ctx.find_tag("status_cost_popover") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"Session cost\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"$2.50\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"Main session\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"$0.60\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\" · 24%\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"Subagents\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"$1.90\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\" · 76%\"") != null);
    try testing.expect(std.mem.find(u8, updated_record, "\"Unpriced calls: 2\"") != null);

    // Moving away closes the popover.
    try renderer.move_to(ctx, "timeline");
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(@as(?titan.Id, null), ctx.find_tag("status_cost_popover"));
    try testing.expect(!app.status.cost_popover.open);
    try testing.expectEqual(titan.Id.none, app.status.cost_popover.card);

    // Hovering when tree_cost is null uses status.cost and does not open status_cost_popover.
    try read_stats(&app, ",\"stats\":{\"cost\":0.75}");
    try testing.expectEqual(@as(?wire.TreeCost, null), app.status.tree_cost);
    try testing.expectEqual(@as(?f64, 0.75), app.status.effective_cost());
    var tip_buf: [Status.COST_TOOLTIP_BYTES_MAX]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), app.status.cost_tooltip(&tip_buf));
    _ = try renderer.settle(ctx, &app);
    try renderer.move_to(ctx, "status_cost");
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(@as(?titan.Id, null), ctx.find_tag("status_cost_popover"));
    try testing.expect(!app.status.cost_popover.open);
    try expect_cost(&app, "\"$0.75\"");

    // Switching sessions while the popover is open resets tree_cost and popover state.
    try read_stats(
        &app,
        ",\"stats\":{\"cost\":0.40,\"tree_cost\":" ++
            "{\"main\":0.40,\"subagents\":0.85,\"total\":1.25,\"unknown\":0}}",
    );
    _ = try renderer.settle(ctx, &app);
    try renderer.move_to(ctx, "status_cost");
    _ = try renderer.settle(ctx, &app);
    try testing.expect(app.status.cost_popover.open);
    try app.set_current("b");
    try testing.expectEqual(@as(?wire.TreeCost, null), app.status.tree_cost);
    try testing.expect(!app.status.cost_popover.open);
    try testing.expectEqual(titan.Id.none, app.status.cost_popover.card);
    _ = try renderer.settle(ctx, &app);
    try testing.expectEqual(@as(?titan.Id, null), ctx.find_tag("status_cost_popover"));
    try expect_cost(&app, null);
}

test "status cost: zero total popover and cell mode fallback render cleanly" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("a");
    try read_stats(
        &app,
        ",\"stats\":{\"cost\":0,\"cost_accounting\":{\"unknown\":0},\"tree_cost\":" ++
            "{\"main\":0,\"subagents\":0,\"total\":0,\"unknown\":0}}",
    );

    // Zero total in pixel mode opens cleanly without division by zero.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var renderer: titan.testing.Testing = .init(gpa, metrics[1]);
        defer renderer.deinit();
        _ = try renderer.settle(ctx, &app);
        try renderer.move_to(ctx, "status_cost");
        _ = try renderer.settle(ctx, &app);
        try testing.expect(ctx.find_tag("status_cost_popover") != null);
        const record = renderer.recorded();
        try testing.expect(std.mem.find(u8, record, "\"Session cost\"") != null);
        try testing.expect(std.mem.find(u8, record, "\" · 0%\"") != null);
    }

    // Cell mode (TUI) renders cleanly and falls back to text tooltip instead of pixel popover.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var renderer: titan.testing.Testing = .init(gpa, metrics[0]);
        defer renderer.deinit();
        _ = try renderer.settle(ctx, &app);
        try renderer.move_to(ctx, "status_cost");
        _ = try renderer.settle(ctx, &app);
        renderer.clock_ms += 600;
        _ = try renderer.settle(ctx, &app);
        try testing.expectEqual(@as(?titan.Id, null), ctx.find_tag("status_cost_popover"));
        try testing.expect(!app.status.cost_popover.open);
        const record = renderer.recorded();
        try testing.expect(std.mem.find(u8, record, "\"$0.00\"") != null);
        try testing.expect(std.mem.find(u8, record, "Main session: $0.00") != null);
    }
}
