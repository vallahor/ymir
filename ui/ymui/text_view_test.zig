const std = @import("std");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const text = @import("text_view.zig");
const buttons = @import("buttons.zig");
const element = @import("element.zig");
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

const Stream = struct {
    fade: text.StreamFade = .{ .start = 4, .since_ms = 0, .duration_ms = 160 },

    pub fn run(screen: Stream, ctx: *context.Context) text.Error!void {
        _ = try text.text_view(ctx, @src(), &.{.{ .paragraph = .{
            .text = "Old new",
            .stream_fade = screen.fade,
            .highlights = &.{.{ .start = 0, .end = 7 }},
        } }}, .{ .width = ctx.metrics.line * 12 });
    }
};

fn stream_run(frame: *const @import("command.zig").Frame, bytes: []const u8) !struct {
    metrics.Rect,
    u8,
} {
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        if (std.mem.eql(u8, frame.bytes(command.kind.text.text), bytes)) {
            return .{ command.box, command.kind.text.color.a };
        }
    }
    return error.LabelNotFound;
}

test "ymui text_view: just the appended suffix fades without moving" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .pixels(.{ .width = 480, .height = 300 }, 1));
    defer setup.deinit();
    const run_frame = @import("renderer.zig").run_frame;
    const first = try run_frame(ctx, &setup, Stream{});
    try std.testing.expect(first.wake_at_ms != null);
    _, const prefix_alpha = try stream_run(&first, "Old ");
    const initial_box, const initial_alpha = try stream_run(&first, "new");
    try std.testing.expectEqual(255, prefix_alpha);
    try std.testing.expectEqual(0, initial_alpha);
    setup.clock_ms = 70;
    const middle = try run_frame(ctx, &setup, Stream{});
    const middle_box, const alpha = try stream_run(&middle, "new");
    try std.testing.expectEqual(initial_box, middle_box);
    try std.testing.expect(alpha > 0 and alpha < 255);
    setup.clock_ms = 160;
    const last = try run_frame(ctx, &setup, Stream{});
    const final_box, const final_alpha = try stream_run(&last, "new");
    try std.testing.expectEqual(initial_box, final_box);
    try std.testing.expectEqual(255, final_alpha);
    try std.testing.expectEqual(null, last.wake_at_ms);
}

test "ymui text_view: streamed text is opaque in cells and with reduced motion" {
    const modes: []const metrics.Metrics = &.{
        .cells(48, 18), .pixels(.{ .width = 480, .height = 300 }, 1),
    };
    for (modes) |mode| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = mode.unit == .pixel });
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, mode);
        defer setup.deinit();
        const frame = try @import("renderer.zig").run_frame(ctx, &setup, Stream{});
        _, const alpha = try stream_run(&frame, "new");
        try std.testing.expectEqual(255, alpha);
        try std.testing.expectEqual(null, frame.wake_at_ms);
    }
}

const CustomBlock = struct {
    const model: text.CustomRenderer = .{ .draw = draw };
    const block_id: text.CustomId = @fromBackingInt(42);
    result: *text.Result,
    clamp: u16 = 3,
    lines: u16 = 2,
    render: bool = true,

    pub fn run(screen: CustomBlock, ctx: *context.Context) text.Error!void {
        screen.result.* = try text.text_view(ctx, @src(), &.{
            .{ .custom = .{ .id = block_id, .lines = screen.lines, .fallback = "Fallback" } },
            .{ .paragraph = .{ .text = "After" } },
        }, .{
            .width = ctx.metrics.line * 10,
            .clamp_lines = screen.clamp,
            .custom_renderer = if (screen.render) &model else null,
        });
    }

    fn draw(
        _: *const text.CustomRenderer,
        ctx: *context.Context,
        block: text.CustomBlock,
        slot: text.CustomSlot,
    ) context.Error!void {
        std.debug.assert(block.id == block_id);
        std.debug.assert(@backingInt(slot.index) == 0);
        _ = try element.box_begin(ctx, @src(), .{
            .tag = "large_custom_child",
            .width = .{ .fixed = slot.width + ctx.metrics.line },
            .height = .{ .fixed = slot.height + ctx.metrics.line },
            .fill = .raised,
        });
        defer element.box_end(ctx);
        _ = try element.label(ctx, @src(), "Widget", .{ .wrap = .none });
    }
};

test "ymui text_view: custom blocks clip their children and use a fixed line budget" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .pixels(.{ .width = 480, .height = 300 }, 1));
    defer setup.deinit();
    var result: text.Result = .{};
    var screen: CustomBlock = .{ .result = &result };
    _ = try setup.settle(ctx, screen);
    const frame = try @import("renderer.zig").run_frame(ctx, &setup, screen);
    var clip: ?metrics.Rect = null;
    var after: ?metrics.Rect = null;
    for (frame.commands) |command| {
        switch (command.kind) {
            .scissor_start => |axes| if (axes.vertical and axes.horizontal) {
                clip = command.box;
            },
            .text => |label| if (std.mem.eql(u8, frame.bytes(label.text), "After")) {
                after = command.box;
            },
            else => {},
        }
    }
    const slot = clip orelse return error.BoxNotFound;
    const child = ctx.box_of(ctx.find_tag("large_custom_child").?).?;
    try std.testing.expectEqual(ctx.metrics.line * 2, slot.height);
    try std.testing.expectEqual(ctx.metrics.line * 10, slot.width);
    try std.testing.expect(slot.height < child.height);
    try std.testing.expect(slot.width < child.width);
    const outside = after orelse return error.LabelNotFound;
    try std.testing.expect(outside.y >= slot.y + slot.height);
    try std.testing.expect(!result.clamped);

    screen.clamp = 1;
    _ = try setup.settle(ctx, screen);
    try std.testing.expect(result.clamped);
    try std.testing.expect(ctx.find_tag("large_custom_child") == null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "After") == null);
}

test "ymui text_view: custom blocks have plain fallback text and reject zero height" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(40, 18));
    defer setup.deinit();
    var result: text.Result = .{};
    var screen: CustomBlock = .{ .result = &result, .render = false };
    _ = try setup.settle(ctx, screen);
    try std.testing.expect(!result.clamped);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "Fallback") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "Widget") == null);
    screen.lines = 0;
    try std.testing.expectError(error.InvalidTextView, setup.settle(ctx, screen));
}

const ParsedBlock = struct {
    const TestFence = enum { @"test-card" };
    const source: text.Block = .{ .code = .{ .language = "test-card", .text = "Parsed body" } };
    block: text.Block,
    render: bool = true,

    pub fn run(screen: ParsedBlock, ctx: *context.Context) text.Error!void {
        _ = try text.text_view(ctx, @src(), &.{screen.block}, .{
            .width = ctx.metrics.line * 16,
            .custom_renderer = if (screen.render) &CustomBlock.model else null,
        });
    }

    fn decline(_: text.Block) ?text.CustomBlock {
        return null;
    }

    fn accept(block: text.Block) ?text.CustomBlock {
        if (block != .code) return null;
        _ = std.meta.stringToEnum(TestFence, block.code.language) orelse return null;
        return .{ .id = CustomBlock.block_id, .lines = 2, .fallback = block.code.text };
    }

    fn invalid(_: text.Block) ?text.CustomBlock {
        return .{ .id = CustomBlock.block_id, .lines = 0 };
    }
};

test "ymui text_view: block parsers run in order and keep unrecognized blocks" {
    const parsers: []const text.BlockParser = &.{ ParsedBlock.decline, ParsedBlock.accept };
    const code: text.Block = .{ .code = .{ .language = "zig", .text = "const line = 1;" } };
    try std.testing.expectEqualDeep(code, try text.parse_block(code, parsers));
    const without_parsers = try text.parse_block(ParsedBlock.source, &.{});
    try std.testing.expectEqualDeep(ParsedBlock.source, without_parsers);

    const parsed = try text.parse_block(ParsedBlock.source, &.{
        ParsedBlock.decline,
        ParsedBlock.accept,
        ParsedBlock.invalid,
    });
    try std.testing.expectEqualDeep(text.Block{ .custom = .{
        .id = CustomBlock.block_id,
        .lines = 2,
        .fallback = "Parsed body",
    } }, parsed);
    try std.testing.expectEqualDeep(parsed, try text.parse_block(parsed, &.{ParsedBlock.invalid}));
}

test "ymui text_view: parser registration and custom output have limits" {
    const excess: [text.BLOCK_PARSERS_MAX + 1]text.BlockParser = @splat(ParsedBlock.decline);
    try std.testing.expectError(error.TextViewLimit, text.parse_block(ParsedBlock.source, &excess));
    try std.testing.expectError(error.InvalidTextView, text.parse_block(ParsedBlock.source, &.{
        ParsedBlock.invalid,
    }));
}

test "ymui text_view: parsed blocks render custom children or show their fallback" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(40, 18));
    defer setup.deinit();
    var screen: ParsedBlock = .{
        .block = try text.parse_block(ParsedBlock.source, &.{ParsedBlock.accept}),
    };
    _ = try setup.settle(ctx, screen);
    try std.testing.expect(ctx.find_tag("large_custom_child") != null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "Parsed body") == null);
    screen.render = false;
    _ = try setup.settle(ctx, screen);
    try std.testing.expect(ctx.find_tag("large_custom_child") == null);
    try std.testing.expect(std.mem.find(u8, setup.recorded(), "Parsed body") != null);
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
const Selectable = struct {
    state: *text.Selection,
    result: *text.Result,
    disabled: bool = false,

    pub fn run(screen: Selectable, ctx: *context.Context) text.Error!void {
        screen.result.* = try text.text_view_selectable(ctx, @src(), &.{
            .{ .paragraph = .{
                .text = "Café guide note",
                .spans = &.{
                    .{ .start = 0, .end = "Café".len, .style = .{ .link = Target } },
                    .{ .start = "Café ".len, .end = "Café guide".len, .style = .strong },
                },
                .highlights = &.{.{ .start = "Café guide ".len, .end = "Café guide note".len }},
            } },
            .{ .paragraph = .{ .text = "End" } },
        }, screen.state, .{
            .tag = "selectable",
            .width = if (ctx.metrics.unit == .cell) 8 else 64,
            .disabled = screen.disabled,
        });
    }
};

fn text_box(frame: *const @import("command.zig").Frame, bytes: []const u8) !metrics.Rect {
    for (frame.commands) |item| {
        if (item.kind != .text) continue;
        if (std.mem.eql(u8, bytes, frame.bytes(item.kind.text.text))) return item.box;
    }
    return error.MissingText;
}

fn point_in(box: metrics.Rect, part: f32) metrics.Point {
    return .{ .x = box.x + part * box.width, .y = box.y + box.height / 2 };
}

fn copy_key(setup: *Testing) !void {
    const key: @import("event.zig").Key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .ctrl = true },
    };
    try setup.push(.{ .key = key });
}

test "ymui text_view selection: drag and Shift cross wraps without opening a link" {
    const run_frame = @import("renderer.zig").run_frame;
    const pixels: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);
    for ([_]metrics.Metrics{ .cells(48, 18), pixels, pixels.with_density(2) }) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var setup: Testing = .init(gpa, frame_metrics);
        defer setup.deinit();
        var state: text.Selection = .{};
        var result: text.Result = .{};
        const screen: Selectable = .{ .state = &state, .result = &result };
        const frame = try run_frame(ctx, &setup, screen);
        const link_box = try text_box(&frame, "Café");
        const guide = try text_box(&frame, "guide");
        const note = try text_box(&frame, "note");
        const end = try text_box(&frame, "End");
        try std.testing.expect(guide.y > link_box.y);
        const start = point_in(link_box, 0.1);
        const stop = point_in(guide, 0.95);
        try setup.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
        try setup.push(.{ .motion = .{ .position = stop, .button = .left } });
        try setup.push(.{ .mouse = .{ .button = .left, .action = .release, .position = stop } });
        _ = try run_frame(ctx, &setup, screen);
        try std.testing.expectEqual(0, state.range().start);
        try std.testing.expectEqual("Café guide".len, state.range().end);
        try std.testing.expectEqual(null, result.link);
        try std.testing.expect(std.mem.find(u8, setup.recorded(), "color=selection") != null);
        try std.testing.expect(std.mem.find(u8, setup.recorded(), "color=text_selection") != null);
        try copy_key(&setup);
        _ = try run_frame(ctx, &setup, screen);
        try std.testing.expectEqualStrings("Café guide", setup.clipboard_text());
        try std.testing.expectEqual(null, result.link);
        try setup.press_key(.right, .{ .shift = true });
        _ = try run_frame(ctx, &setup, screen);
        try std.testing.expectEqual("Café guide ".len, state.range().end);
        const farther = point_in(end, 0.95);
        const mods: @import("event.zig").Modifiers = .{ .shift = true };
        try setup.push(.{ .mouse = .{
            .position = farther,
            .button = .left,
            .action = .press,
            .mods = mods,
        } });
        try setup.push(.{ .mouse = .{
            .position = farther,
            .button = .left,
            .action = .release,
            .mods = mods,
        } });
        try copy_key(&setup);
        _ = try run_frame(ctx, &setup, screen);
        try std.testing.expectEqualStrings("Café guide note\nEnd", setup.clipboard_text());
        try std.testing.expectEqual(null, result.link);
        try std.testing.expectEqual(0, state.range().start);
        try std.testing.expect(note.y < end.y);
    }
}

test "ymui text_view selection: only a click activates a link" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var setup: Testing = .init(gpa, .cells(48, 18));
    defer setup.deinit();
    var state: text.Selection = .{};
    var result: text.Result = .{};
    const screen: Selectable = .{ .state = &state, .result = &result };
    const run_frame = @import("renderer.zig").run_frame;
    const frame = try run_frame(ctx, &setup, screen);
    const link_box = try text_box(&frame, "Café");
    const origin = point_in(link_box, 0.9);
    const left = point_in(link_box, 0.1);
    try setup.push(.{ .mouse = .{ .position = origin, .button = .left, .action = .press } });
    try setup.push(.{ .motion = .{ .position = left, .button = .left } });
    _ = try run_frame(ctx, &setup, screen);
    try std.testing.expect(state.range().end > state.range().start);
    try setup.push(.{ .mouse = .{ .position = origin, .button = .left, .action = .release } });
    _ = try run_frame(ctx, &setup, screen);
    try std.testing.expectEqual(null, result.link);
    try setup.click(origin);
    _ = try run_frame(ctx, &setup, screen);
    try std.testing.expectEqualStrings(Target, result.link.?);
    try setup.press_key(.left, .{ .shift = true });
    try copy_key(&setup);
    _ = try run_frame(ctx, &setup, screen);
    try std.testing.expectEqualStrings("é", setup.clipboard_text());
    try std.testing.expectEqual(null, result.link);
    var disabled = screen;
    disabled.disabled = true;
    try setup.click(origin);
    _ = try run_frame(ctx, &setup, disabled);
    try std.testing.expectEqual(null, result.link);
}
