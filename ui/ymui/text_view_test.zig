const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const text = @import("text_view.zig");
const buttons = @import("buttons.zig");
const Testing = @import("testing.zig").Testing;
const gpa = std.testing.allocator;

const Code = "const value = 1;\n// second line";
const Target = "https://example.test/guide";
const blocks: []const text.Block = &.{
    .{ .heading = .{ .level = .h2, .text = .{ .text = "Guide" } } },
    .{ .paragraph = .{ .text = "Use cmd now", .spans = &.{
        .{ .start = 0, .end = 3, .style = .emphasis },
        .{ .start = 4, .end = 7, .style = .code },
        .{ .start = 8, .end = 11, .style = .{ .link = Target } },
    } } },
    .{ .list = &.{.{ .text = .{ .text = "Ready" }, .bullet = .{ .task = true } }} },
    .{ .quote = .{ .text = "Read only" } },
    .{ .code = .{ .text = Code, .language = "zig" } },
};

const Screen = struct {
    result: *text.Result,
    clamp: ?u16 = null,
    disabled: bool = false,

    pub fn run(screen: Screen, ctx: *context.Context) text.Error!void {
        screen.result.* = try text.text_view(ctx, @src(), blocks, .{
            .tag = "text",
            .width = ctx.metrics.size.width / 2,
            .clamp_lines = screen.clamp,
            .disabled = screen.disabled,
        });
    }
};

fn geometry(frame_metrics: metrics.Metrics) !void {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, frame_metrics);
    defer setup.deinit();
    var result: text.Result = .{};
    _ = try setup.settle(ctx, Screen{ .result = &result });
    const box = ctx.box_of(ctx.find_tag("text").?).?;
    try std.testing.expectEqual(frame_metrics.size.width / 2, box.width);
    const record = setup.recorded();
    try std.testing.expect(std.mem.find(u8, record, "role=h2 color=strong \"Guide\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "role=mono color=accent \"cmd\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"☑\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"Read only\"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"// second line\"") != null);
    try std.testing.expect(!result.clamped);
    _ = try setup.settle(ctx, Screen{ .result = &result, .clamp = 2 });
    try std.testing.expect(result.clamped);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"…\"") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "\"Read only\"") == null);
    try std.testing.expect(ctx.box_of(ctx.find_tag("text").?).?.height < box.height);
}

test "ymui text_view: block geometry and clamp in cells" {
    try geometry(.cells(48, 18));
}

test "ymui text_view: block geometry and clamp in pixels" {
    try geometry(.pixels(.{ .width = 400, .height = 300 }, 1));
}

test "ymui text_view: keyboard activation returns links and copies source code" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 18));
    defer setup.deinit();
    var result: text.Result = .{};
    const screen: Screen = .{ .result = &result };
    _ = try setup.settle(ctx, screen);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, screen);
    try setup.press_key(.enter, .{});
    _ = try setup.settle(ctx, screen);
    try std.testing.expect(result.link != null);
    try std.testing.expectEqualStrings(Target, result.link.?);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, screen);
    try setup.press_key(.enter, .{});
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqualStrings(Code, setup.clipboard_text());
    try setup.press_key(.tab, .{});
    try setup.press_key(.enter, .{});
    _ = try setup.settle(ctx, Screen{ .result = &result, .disabled = true });
    try std.testing.expectEqual(null, result.link);
}

const INSPECT: text.CodeAction = @fromBackingInt(7);

const CustomActions = struct {
    result: *text.Result,
    disabled: bool = false,
    clamp: ?u16 = null,

    pub fn run(screen: CustomActions, ctx: *context.Context) text.Error!void {
        screen.result.* = try text.text_view(ctx, @src(), &.{
            .{ .code = .{ .text = "a = 1", .language = "Inspect first" } },
            .{ .code = .{ .text = "b = 2", .language = "Inspect second" } },
        }, .{
            .width = ctx.metrics.size.width / 2,
            .code_actions = draw,
            .disabled = screen.disabled,
            .clamp_lines = screen.clamp,
        });
    }

    fn draw(
        ctx: *context.Context,
        code: text.Code,
        options: text.CodeActionOptions,
    ) context.Error!?text.CodeAction {
        const tag = if (@backingInt(options.block) == 0) "inspect_first" else "inspect_second";
        if (try buttons.button(ctx, @src(), code.language, .{
            .tag = tag,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        })) return INSPECT;
        return null;
    }
};

test "ymui text_view: custom code actions activate only their own block" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .pixels(.{ .width = 480, .height = 300 }, 1));
    defer setup.deinit();
    var result: text.Result = .{};
    var screen: CustomActions = .{ .result = &result };
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(null, result.code_action);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "Copy code") == null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "Inspect second") != null);
    try setup.click_tag(ctx, "inspect_second");
    _ = try setup.settle(ctx, screen);
    const picked = result.code_action orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(text.BlockIndex, @fromBackingInt(1)), picked.block);
    try std.testing.expectEqual(INSPECT, picked.action);

    screen.disabled = true;
    _ = try setup.settle(ctx, screen);
    try setup.click_tag(ctx, "inspect_second");
    _ = try setup.settle(ctx, screen);
    try std.testing.expectEqual(null, result.code_action);
}

const SearchMarks = struct {
    const SOURCE = "go éab cd end";
    const RANGES: []const text.RangeHighlight = &.{
        .{ .start = 1, .end = 10 },
        .{ .start = 3, .end = 7, .fill = .selection },
    };

    result: *text.Result,
    highlights: []const text.RangeHighlight = RANGES,

    pub fn run(screen: SearchMarks, ctx: *context.Context) text.Error!void {
        screen.result.* = try text.text_view(ctx, @src(), &.{.{ .paragraph = .{
            .text = SOURCE,
            .spans = &.{
                .{ .start = 0, .end = 3, .style = .code },
                .{ .start = 3, .end = 10, .style = .{ .link = Target } },
            },
            .highlights = screen.highlights,
        } }}, .{ .tag = "marked_text", .width = 6 });
    }
};

test "ymui text_view: range backgrounds cross style and wrap boundaries in cells" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 18));
    defer setup.deinit();
    var result: text.Result = .{};
    const plain: SearchMarks = .{ .result = &result, .highlights = &.{} };
    _ = try setup.settle(ctx, plain);
    const bounds = ctx.box_of(ctx.find_tag("marked_text").?).?;
    const marked: SearchMarks = .{ .result = &result };
    _ = try setup.settle(ctx, marked);
    try std.testing.expectEqual(bounds, ctx.box_of(ctx.find_tag("marked_text").?).?);
    const record = setup.recorded();
    try std.testing.expect(std.mem.find(u8, record, "color=text_selection radius=none") != null);
    try std.testing.expect(std.mem.find(u8, record, "color=selection radius=none") != null);
    try std.testing.expect(std.mem.find(u8, record, "role=mono color=accent \"o \"") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"éab\" underline link=") != null);
    try std.testing.expect(std.mem.find(u8, record, "\"cd\" underline link=") != null);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, marked);
    try setup.press_key(.enter, .{});
    _ = try setup.settle(ctx, marked);
    const link = result.link orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(Target, link);
}

test "ymui text_view: range backgrounds reject a boundary inside a UTF-8 code point" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 18));
    defer setup.deinit();
    var result: text.Result = .{};
    const invalid: SearchMarks = .{
        .result = &result,
        .highlights = &.{.{ .start = 4, .end = 7 }},
    };
    try std.testing.expectError(error.InvalidTextView, setup.settle(ctx, invalid));
}

test "ymui text_view: range background limit rejects an oversized set" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 18));
    defer setup.deinit();
    var result: text.Result = .{};
    const ranges: [text.HIGHLIGHTS_MAX + 1]text.RangeHighlight = @splat(.{ .start = 0, .end = 1 });
    const invalid: SearchMarks = .{ .result = &result, .highlights = &ranges };
    try std.testing.expectError(error.TextViewLimit, setup.settle(ctx, invalid));
}

test "ymui text_view: clamped code has no action and the visible action accepts keys" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 18));
    defer setup.deinit();
    var result: text.Result = .{};
    const screen: CustomActions = .{ .result = &result, .clamp = 1 };
    _ = try setup.settle(ctx, screen);
    try std.testing.expect(result.clamped);
    try std.testing.expect(ctx.find_tag("inspect_second") == null);
    try setup.press_key(.tab, .{});
    _ = try setup.settle(ctx, screen);
    try setup.press_key(.enter, .{});
    _ = try setup.settle(ctx, screen);
    const picked = result.code_action orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(text.BlockIndex, @fromBackingInt(0)), picked.block);
    try std.testing.expectEqual(INSPECT, picked.action);
}
