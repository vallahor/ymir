//! Tests of the paint of the render commands, the renderer and the frame loop: the cell rules
//! of 14-tui section 3 (rounding, border padding, corners, text, clip), the golden bytes of a
//! frame with the caret, and whole frames through the libghostty-vt terminal model.

const std = @import("std");
const vt = @import("ghostty-vt");
const ymui = @import("ymui");
const cells = @import("cells.zig");
const paint = @import("paint.zig");
const renderer_file = @import("renderer.zig");
const cells_test = @import("cells_test.zig");
const diff = @import("diff.zig");

const Buffer = cells.Buffer;
const Color = cells.Color;
const Command = ymui.Command;
const UserData = ymui.command.UserData;
const Rgba = ymui.command.Rgba;
const Frame = ymui.Frame;
const Renderer = renderer_file.Renderer;
const gpa = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const expect_row = cells_test.expect_row;

const RED: Rgba = .{ .r = 255, .a = 255 };
const GREEN: Rgba = .{ .g = 255, .a = 255 };
const BLUE: Rgba = .{ .b = 255, .a = 255 };
const GRAY: Rgba = .{ .r = 40, .g = 40, .b = 40, .a = 255 };
const WHITE: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

fn frame_of(commands: []const Command, data: []const UserData, text: []const u8) Frame {
    return .{ .metrics = .cells(10, 4), .commands = commands, .data = data, .text = text };
}

fn data_at(index: u32) ymui.command.DataIndex {
    return @fromBackingInt(index);
}

fn rgb(color: Rgba) Color {
    return .rgb(color.r, color.g, color.b);
}

test "tui paint: rule 1, the edges round and the widths follow" {
    var buffer: Buffer = try .init(gpa, 10, 1);
    defer buffer.deinit(gpa);
    const third: f32 = 10.0 / 3.0;
    const commands = [_]Command{
        .{ .box = .{ .x = 0, .width = third, .height = 1 }, .kind = .{ .rectangle = .{ .color = RED } } },
        .{ .box = .{ .x = third, .width = third, .height = 1 }, .kind = .{ .rectangle = .{ .color = GREEN } } },
        .{ .box = .{ .x = 2 * third, .width = third, .height = 1 }, .kind = .{ .rectangle = .{ .color = BLUE } } },
    };
    paint.paint(&frame_of(&commands, &.{}, ""), &buffer, .{});
    const expected = [10]Rgba{ RED, RED, RED, GREEN, GREEN, GREEN, GREEN, BLUE, BLUE, BLUE };
    for (expected, 0..) |color, x| try expectEqual(rgb(color), buffer.cell(@intCast(x), 0).style.bg);
}

fn paint_border(buffer: *Buffer, data: UserData, sides: ymui.command.Sides) void {
    buffer.clear();
    const box: ymui.metrics.Rect = .{ .width = 6, .height = 3 };
    const commands = [_]Command{
        .{ .box = box, .data = data_at(0), .kind = .{ .rectangle = .{ .color = GRAY } } },
        .{ .box = box, .data = data_at(0), .kind = .{ .border = .{ .color = WHITE, .width = sides } } },
    };
    paint.paint(&frame_of(&commands, &.{data}, ""), buffer, .{});
}

test "tui paint: rule 3, the corners follow the radius and the focus" {
    var buffer: Buffer = try .init(gpa, 6, 3);
    defer buffer.deinit(gpa);
    const all: ymui.command.Sides = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 };
    paint_border(&buffer, .{ .border = .thin }, all);
    try expect_row(&buffer, 0, "┌────┐");
    try expect_row(&buffer, 1, "│    │");
    try expect_row(&buffer, 2, "└────┘");
    // The glyph keeps the fill under it.
    try expectEqual(rgb(GRAY), buffer.cell(0, 0).style.bg);
    try expectEqual(rgb(WHITE), buffer.cell(0, 0).style.fg);
    paint_border(&buffer, .{ .border = .thin, .radius = .round }, all);
    try expect_row(&buffer, 0, "╭────╮");
    try expect_row(&buffer, 2, "╰────╯");
    // A square focus ring is heavy; a round one keeps the light lines.
    paint_border(&buffer, .{ .border = .focus }, all);
    try expect_row(&buffer, 0, "┏━━━━┓");
    try expect_row(&buffer, 1, "┃    ┃");
    try expect_row(&buffer, 2, "┗━━━━┛");
    paint_border(&buffer, .{ .border = .focus, .radius = .round }, all);
    try expect_row(&buffer, 0, "╭────╮");
    try expect_row(&buffer, 1, "│    │");
    // One side: a line, no corners.
    paint_border(&buffer, .{ .border = .thin }, .{ .bottom = 1 });
    try expect_row(&buffer, 0, "      ");
    try expect_row(&buffer, 2, "──────");
}

test "tui paint: the terminal's own colors, a selection apart from the focus and the hover" {
    var buffer: Buffer = try .init(gpa, 4, 4);
    defer buffer.deinit(gpa);
    const colors = ymui.themes.theme(.terminal).colors;
    const row: ymui.metrics.Rect = .{ .width = 4, .height = 1 };
    const data = [_]UserData{
        .{ .color = .selection },
        .{ .color = .focus },
        .{ .color = .hover },
        .{ .color = .diff_add },
    };
    var commands: [8]Command = undefined;
    for (data, 0..) |item, index| {
        var box = row;
        box.y = @floatFromInt(index);
        const fill: Command.Kind = .{ .rectangle = .{ .color = colors.get(item.color) } };
        commands[index * 2] = .{ .box = box, .data = data_at(@intCast(index)), .kind = fill };
        const letter: Command.Kind = .{ .text = .{
            .text = .{ .start = 0, .len = 1 },
            .color = colors.get(.text),
        } };
        commands[index * 2 + 1] = .{ .box = box, .kind = letter };
    }
    var frame = frame_of(&commands, &data, "a");
    frame.source = .terminal;
    paint.paint(&frame, &buffer, .{});
    const selection = buffer.cell(0, 0).style;
    const focus = buffer.cell(0, 1).style;
    const hover = buffer.cell(0, 2).style;
    try expectEqual(cells.Mods{ .reverse = true }, selection.mods);
    try expectEqual(cells.Mods{ .bold = true }, focus.mods);
    try expectEqual(cells.Mods{ .underline = .single }, hover.mods);
    // No surface fill: the text and the fills keep the terminal's default colors.
    for ([_]cells.Style{ selection, focus, hover }) |style| {
        try expectEqual(Color.default, style.fg);
        try expectEqual(Color.default, style.bg);
    }
    // The diff fill is a color of the 16: green.
    try expectEqual(Color.palette(2), buffer.cell(0, 3).style.bg);
}

test "tui paint: text roles, modifiers, links and the fill under the text" {
    var buffer: Buffer = try .init(gpa, 10, 4);
    defer buffer.deinit(gpa);
    const url = "https://x.test";
    const text = "HsiL" ++ url;
    const line: ymui.metrics.Rect = .{ .width = 1, .height = 1 };
    const data = [_]UserData{
        .{ .role = .h1 },
        .{ .role = .small },
        .{ .mods = .{ .italic = true, .strike = true, .underline = true } },
        .{ .link = .{ .start = 4, .len = url.len } },
    };
    const commands = [_]Command{
        .{ .box = .{ .width = 10, .height = 1 }, .kind = .{ .rectangle = .{ .color = GRAY } } },
        .{ .box = line, .data = data_at(0), .kind = .{ .text = .{ .text = .{ .start = 0, .len = 1 }, .color = WHITE } } },
        .{ .box = .{ .y = 1, .width = 1, .height = 1 }, .data = data_at(1), .kind = .{ .text = .{ .text = .{ .start = 1, .len = 1 }, .color = WHITE } } },
        .{ .box = .{ .y = 2, .width = 1, .height = 1 }, .data = data_at(2), .kind = .{ .text = .{ .text = .{ .start = 2, .len = 1 }, .color = WHITE } } },
        .{ .box = .{ .y = 3, .width = 1, .height = 1 }, .data = data_at(3), .kind = .{ .text = .{ .text = .{ .start = 3, .len = 1 }, .color = .{} } } },
    };
    paint.paint(&frame_of(&commands, &data, text), &buffer, .{});
    const h1 = buffer.cell(0, 0).style;
    try expectEqual(cells.Mods{ .bold = true, .underline = .single }, h1.mods);
    try expectEqual(rgb(WHITE), h1.fg);
    try expectEqual(rgb(GRAY), h1.bg);
    try expectEqual(cells.Mods{ .dim = true }, buffer.cell(0, 1).style.mods);
    try expectEqual(cells.Mods{ .italic = true, .strike = true, .underline = .single }, buffer.cell(0, 2).style.mods);
    const linked = buffer.cell(0, 3).style;
    try std.testing.expectEqualStrings(url, buffer.link_url(linked.link).?);
    // No color: the terminal's default.
    try expectEqual(Color.default, linked.fg);
    try expectEqual(Color.default, linked.bg);
    try expectEqual(cells.Mods{ .bold = true }, paint.role_mods(.h2));
    try expectEqual(cells.Mods{ .bold = true }, paint.role_mods(.h3));
    try expectEqual(cells.Mods{ .bold = true }, paint.role_mods(.bold));
    try expectEqual(cells.Mods{}, paint.role_mods(.mono));
}

fn text_command(x: f32, start: u32, len: u32) Command {
    return .{ .box = .{ .x = x, .width = @floatFromInt(len), .height = 1 }, .kind = .{ .text = .{ .text = .{ .start = start, .len = len }, .color = .{} } } };
}

fn scissor(x: f32, width: f32) Command {
    return .{ .box = .{ .x = x, .width = width, .height = 1 }, .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } } };
}

const SCISSOR_END: Command = .{ .box = .{}, .kind = .scissor_end };

test "tui paint: scissors nest, an end restores, an end without a start does nothing" {
    var buffer: Buffer = try .init(gpa, 10, 1);
    defer buffer.deinit(gpa);
    const text = "abcdefghzy";
    const commands = [_]Command{
        scissor(2, 3),
        // Nested: the clip is the overlap, 3 to 5.
        scissor(3, 10),
        text_command(0, 0, 8),
        SCISSOR_END,
        // Back in the outer clip, 2 to 5.
        text_command(2, 1, 1),
        SCISSOR_END,
        SCISSOR_END,
        text_command(9, 8, 1),
        text_command(8, 9, 1),
    };
    paint.paint(&frame_of(&commands, &.{}, text), &buffer, .{});
    try expect_row(&buffer, 0, "  bde   yz");
}

test "tui paint: rule 4 at a scissor edge, and the clip limit" {
    var buffer: Buffer = try .init(gpa, 6, 1);
    defer buffer.deinit(gpa);
    const text = "a日qr";
    const wide: Command = .{ .box = .{ .width = 3, .height = 1 }, .kind = .{ .text = .{ .text = .{ .start = 0, .len = 4 }, .color = .{} } } };
    const edge = [_]Command{ scissor(0, 2), wide, SCISSOR_END };
    paint.paint(&frame_of(&edge, &.{}, text), &buffer, .{});
    try expect_row(&buffer, 0, "a     ");
    // Past the limit a scissor clips everything until its end.
    buffer.clear();
    var commands: [paint.CLIP_DEPTH_MAX * 2 + 4]Command = undefined;
    var len: usize = 0;
    for (0..paint.CLIP_DEPTH_MAX + 1) |_| {
        commands[len] = scissor(0, 6);
        len += 1;
    }
    commands[len] = text_command(0, 4, 1);
    commands[len + 1] = SCISSOR_END;
    commands[len + 2] = text_command(1, 5, 1);
    len += 3;
    paint.paint(&frame_of(commands[0..len], &.{}, text), &buffer, .{});
    try expect_row(&buffer, 0, " r    ");
}

test "tui paint: a translucent fill keeps the text and mixes the colors" {
    var buffer: Buffer = try .init(gpa, 2, 1);
    defer buffer.deinit(gpa);
    const full: ymui.metrics.Rect = .{ .width = 2, .height = 1 };
    const commands = [_]Command{
        .{ .box = full, .kind = .{ .rectangle = .{ .color = RED } } },
        .{ .box = .{ .width = 1, .height = 1 }, .kind = .{ .text = .{ .text = .{ .start = 0, .len = 1 }, .color = WHITE } } },
        .{ .box = full, .kind = .{ .rectangle = .{ .color = .{ .a = 128 } } } },
        // Alpha 0 draws nothing.
        .{ .box = full, .kind = .{ .rectangle = .{ .color = .{ .r = 9 } } } },
    };
    paint.paint(&frame_of(&commands, &.{}, "a"), &buffer, .{});
    try expect_row(&buffer, 0, "a ");
    try expectEqual(Color.rgb(127, 127, 127), buffer.cell(0, 0).style.fg);
    try expectEqual(Color.rgb(127, 0, 0), buffer.cell(0, 0).style.bg);
    try expectEqual(Color.rgb(127, 0, 0), buffer.cell(1, 0).style.bg);
}

test "tui paint: overlays and custom commands draw nothing; an image is a placeholder in its box" {
    var buffer: Buffer = try .init(gpa, 6, 1);
    defer buffer.deinit(gpa);
    const box: ymui.metrics.Rect = .{ .width = 3, .height = 1 };
    const commands = [_]Command{
        .{ .box = box, .kind = .{ .overlay_start = .{ .color = RED } } },
        .{ .box = box, .kind = .{ .custom = .{ .color = RED } } },
        .{ .box = box, .kind = .overlay_end },
    };
    paint.paint(&frame_of(&commands, &.{}, ""), &buffer, .{});
    try expect_row(&buffer, 0, "      ");
    const image = [_]Command{.{ .box = box, .kind = .{ .image = .{ .color = RED } } }};
    paint.paint(&frame_of(&image, &.{}, ""), &buffer, .{});
    try expect_row(&buffer, 0, "[im   ");
}

test "popup drag: the cell shadow dims the row below and preserves its text" {
    var buffer: Buffer = try .init(gpa, 1, 2);
    defer buffer.deinit(gpa);
    const commands = [_]Command{
        .{ .box = .{ .width = 1, .height = 2 }, .kind = .{ .rectangle = .{ .color = RED } } },
        .{
            .box = .{ .y = 1, .width = 1, .height = 1 },
            .kind = .{ .text = .{ .color = WHITE, .text = .{ .start = 0, .len = 1 } } },
        },
        .{ .box = .{ .width = 1, .height = 1 }, .kind = .{ .custom = .{ .popup_shadow = .{
            .color = .{ .a = 110 },
            .offset_y = 1,
            .blur = 0,
            .radius = 0,
        } } } },
    };
    paint.paint(&frame_of(&commands, &.{}, "x"), &buffer, .{});
    try expect_row(&buffer, 1, "x");
    try expectEqual(rgb(RED), buffer.cell(0, 0).style.bg);
    try expectEqual(Color.rgb(145, 0, 0), buffer.cell(0, 1).style.bg);
}

// The renderer.

fn draw(r: *Renderer, frame: *const Frame) ![]const u8 {
    try r.begin_frame();
    try r.end_frame(frame);
    return r.output.written();
}

test "tui renderer: golden bytes of frames with the caret, no change, and a resize" {
    var r: Renderer = undefined;
    try r.init(gpa, std.testing.io, 4, 1, .{});
    defer r.deinit();
    const commands = [_]Command{text_command(0, 0, 2)};
    var frame = frame_of(&commands, &.{}, "ab");
    frame.extras.caret = .{ .box = .{ .x = 2, .width = 1, .height = 1 }, .shape = .bar };
    try std.testing.expectEqualStrings("\x1b[?2026h\x1b[0m\x1b[2J\x1b[Hab" ++
        "\x1b[1;3H\x1b[6 q\x1b[?25h\x1b[?2026l", try draw(&r, &frame));
    // The same frame: no byte.
    try std.testing.expectEqualStrings("", try draw(&r, &frame));
    // The caret moves alone.
    frame.extras.caret.?.box.x = 3;
    try std.testing.expectEqualStrings("\x1b[?2026h\x1b[1;4H\x1b[?2026l", try draw(&r, &frame));
    // No caret: the cursor hides.
    frame.extras.caret = null;
    try std.testing.expectEqualStrings("\x1b[?2026h\x1b[?25l\x1b[?2026l", try draw(&r, &frame));
    // A resize clears the screen and draws it whole.
    try r.resize(5, 1);
    try expectEqual(5, r.metrics().size.width);
    try std.testing.expectEqualStrings("\x1b[?2026h\x1b[0m\x1b[2J\x1b[Hab\x1b[?2026l", try draw(&r, &frame));
    try expectEqual(2, r.last.cells);
}

const Titled = struct {
    title: []const u8,

    pub fn run(screen: Titled, ctx: *ymui.Context) ymui.context.Error!void {
        try ctx.set_title(screen.title);
        _ = try ymui.label(ctx, @src(), "ab", .{});
    }
};

test "tui title: a frame writes OSC 2 with the clean title only when it changes" {
    var r: Renderer = undefined;
    try r.init(gpa, std.testing.io, 4, 1, .{});
    defer r.deinit();
    const ctx = try ymui.Context.create(gpa, .{ .theme = ymui.themes.theme(.targino) });
    defer ctx.destroy(gpa);
    // The first frame: the screen, then the title without its control bytes.
    _ = try ymui.renderer.run_frame(ctx, &r, Titled{ .title = "fix\x1b]2;x\x07 it" });
    const screen = "\x1b[?2026h\x1b[0m\x1b[2J\x1b[H\x1b[38;2;169;141;146mab\x1b[0m";
    const end = "\x1b[?2026l";
    const clean = "\x1b]2;fix]2;x it\x1b\\";
    try std.testing.expectEqualStrings(screen ++ clean ++ end, r.output.written());
    // The same title and screen: no byte.
    _ = try ymui.renderer.run_frame(ctx, &r, Titled{ .title = "fix\x1b]2;x\x07 it" });
    try std.testing.expectEqualStrings("", r.output.written());
    // A new title alone.
    _ = try ymui.renderer.run_frame(ctx, &r, Titled{ .title = "next" });
    const next = "\x1b]2;next\x1b\\";
    try std.testing.expectEqualStrings("\x1b[?2026h" ++ next ++ end, r.output.written());
    // A resize draws the screen whole, with the title.
    try r.resize(5, 1);
    _ = try ymui.renderer.run_frame(ctx, &r, Titled{ .title = "next" });
    try std.testing.expectEqualStrings(screen ++ next ++ end, r.output.written());
}

test "tui renderer: the measure follows the width method" {
    var r: Renderer = undefined;
    try r.init(gpa, std.testing.io, 4, 1, .{});
    defer r.deinit();
    const family = "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}";
    try expectEqual(3, r.measure_text(.ui, "a日").width);
    try expectEqual(1, r.measure_text(.h1, "e\u{301}").width);
    try expectEqual(2, r.measure_text(.ui, family).width);
    try expectEqual(1, r.measure_text(.ui, "a").height);
    r.options.paint.method = .wcwidth;
    try expectEqual(2, r.measure_text(.ui, family).width);
    try expectEqual(0, r.measure_text(.ui, "\x07").width);
}

test "tui renderer: the frame loop draws after an event or a due timer only" {
    const idle: renderer_file.Schedule = .{};
    try std.testing.expect(!idle.due(1000));
    try expectEqual(null, idle.timeout_ms(1000));
    try std.testing.expect((renderer_file.Schedule{ .input = true }).due(0));
    var frame = frame_of(&.{}, &.{}, "");
    frame.wake_at_ms = 1500;
    const timer: renderer_file.Schedule = .after_frame(&frame, 1000);
    try std.testing.expect(!timer.due(1499));
    try std.testing.expect(timer.due(1500));
    try expectEqual(500, timer.timeout_ms(1000));
    try expectEqual(0, timer.timeout_ms(2000));
    // A refresh: the next frame after the frame interval, or the timer if it is sooner.
    frame.refresh = @src();
    try expectEqual(1000 + renderer_file.FRAME_INTERVAL_MS, renderer_file.Schedule.after_frame(&frame, 1000).wake_at_ms);
    try expectEqual(1500, renderer_file.Schedule.after_frame(&frame, 1495).wake_at_ms);
    try std.testing.expect(renderer_file.is_quit(.{ .key = .{ .code = .codepoint, .codepoint = 'c', .mods = .{ .ctrl = true } } }));
    try std.testing.expect(!renderer_file.is_quit(.{ .key = .{ .code = .codepoint, .codepoint = 'c' } }));
    try std.testing.expect(!renderer_file.is_quit(.{ .key = .{ .code = .codepoint, .codepoint = 'q' } }));
}

test "tui renderer: the probe picks OSC 66, then mode 2027, else wcwidth" {
    var report: renderer_file.ProbeReport = .{};
    try expectEqual(cells.WidthMethod.wcwidth, report.method());
    report.add(.{ .mode_report = .{ .mode = 2027, .state = 2 } });
    try expectEqual(cells.WidthMethod.grapheme_cluster, report.method());
    report.add(.{ .mode_report = .{ .mode = 2027, .state = 4 } });
    try expectEqual(cells.WidthMethod.wcwidth, report.method());
    report.add(.{ .cursor_position = .{ .row = 0, .column = 0 } });
    try expectEqual(cells.WidthMethod.wcwidth, report.method());
    report.add(.{ .cursor_position = .{ .row = 0, .column = 1 } });
    try expectEqual(cells.WidthMethod.explicit, report.method());
    try std.testing.expect(!report.done);
    report.add(.primary_attributes);
    try std.testing.expect(report.done);
}

const BoxWithLabel = struct {
    pub fn run(_: BoxWithLabel, ctx: *ymui.Context) ymui.context.Error!void {
        _ = try ymui.box_begin(ctx, @src(), .{ .padding = .md, .border = .thin, .fill = .surface, .radius = .round });
        _ = try ymui.label(ctx, @src(), "save", .{});
        ymui.box_end(ctx);
    }
};

/// Frames of `app` through the renderer and the terminal model: the grid equals the front
/// buffer after each frame.
const ModelRun = struct {
    terminal: vt.Terminal,
    r: Renderer,
    ctx: *ymui.Context,

    fn init(run: *ModelRun, cols: u16, rows: u16) !void {
        run.terminal = try .init(std.testing.io, gpa, .{ .cols = cols, .rows = rows });
        errdefer run.terminal.deinit(gpa);
        cells_test.feed(&run.terminal, "\x1b[?2027h");
        try run.r.init(gpa, std.testing.io, cols, rows, .{});
        errdefer run.r.deinit();
        run.ctx = try ymui.Context.create(gpa, .{});
    }

    fn deinit(run: *ModelRun) void {
        run.ctx.destroy(gpa);
        run.r.deinit();
        run.terminal.deinit(gpa);
    }

    fn frame(run: *ModelRun, app: anytype) !void {
        _ = try ymui.renderer.run_frame(run.ctx, &run.r, app);
        cells_test.feed(&run.terminal, run.r.output.written());
        try cells_test.expect_model(&run.terminal, &run.r.front, run.r.options.depth);
    }
};

test "tui renderer: rule 2, a box with a label keeps its border off the text" {
    var run: ModelRun = undefined;
    try run.init(20, 5);
    defer run.deinit();
    try run.frame(BoxWithLabel{});
    try expect_row(&run.r.front, 0, "╭────╮              ");
    try expect_row(&run.r.front, 1, "│save│              ");
    try expect_row(&run.r.front, 2, "╰────╯              ");
    const theme = ymui.command.Theme.default;
    try expectEqual(rgb(theme.rgba(.surface)), run.r.front.cell(1, 1).style.bg);
    try expectEqual(rgb(theme.rgba(.text)), run.r.front.cell(1, 1).style.fg);
    try expectEqual(rgb(theme.rgba(.border)), run.r.front.cell(0, 0).style.fg);
}

const FocusedField = struct {
    buffer: *ymui.TextField.TextBuffer,

    pub fn run(screen: FocusedField, ctx: *ymui.Context) ymui.context.Error!void {
        _ = try ymui.TextField.new(.none).value(screen.buffer)
            .focus(true)
            .show(ctx, @src());
    }
};

test "tui renderer: the selected range of a focused input has its own fill" {
    var run: ModelRun = undefined;
    try run.init(12, 3);
    defer run.deinit();
    var bytes: [16]u8 = undefined;
    var buffer: ymui.TextField.TextBuffer = .init(&bytes);
    try buffer.set("hello");
    const screen: FocusedField = .{ .buffer = &buffer };
    try run.frame(screen);
    try run.frame(screen);
    // Shift+Left twice selects "lo".
    const shift_left: ymui.event.Data = .{ .key = .{ .code = .left, .mods = .{ .shift = true } } };
    try run.r.event_list.append(gpa, shift_left);
    try run.r.event_list.append(gpa, shift_left);
    try run.frame(screen);
    try expect_row(&run.r.front, 1, "│hello     │");
    const theme = ymui.command.Theme.default;
    const selected = rgb(theme.rgba(.text_selection));
    const field = rgb(theme.rgba(.input));
    for (1..4) |x| try expectEqual(field, run.r.front.cell(@intCast(x), 1).style.bg);
    for (4..6) |x| try expectEqual(selected, run.r.front.cell(@intCast(x), 1).style.bg);
    try expectEqual(rgb(theme.rgba(.text)), run.r.front.cell(4, 1).style.fg);
    // The fill differs from the fills of a chosen, focused or hovered row around the input.
    for ([_]ymui.command.ColorToken{ .surface, .selection, .hover, .raised }) |token| {
        try std.testing.expect(!std.meta.eql(selected, rgb(theme.rgba(token))));
    }
}

test "tui paint: the selection fill differs from the focus fill at every depth" {
    // A row on the selection fill with a text over it, then a row on each fill around it: the
    // focus look (`hover`), the selected row of a pane without focus (`raised`), the selected
    // text of an input, a pane, and the plain background.
    const theme = ymui.command.Theme.default;
    const tokens = [_]ymui.command.ColorToken{
        .selection,
        .hover,
        .raised,
        .text_selection,
        .surface,
        .background,
    };
    var commands: [tokens.len + 1]Command = undefined;
    var data: [tokens.len + 1]UserData = undefined;
    for (tokens, 0..) |token, y| {
        const box: ymui.metrics.Rect = .{ .y = @floatFromInt(y), .width = 4, .height = 1 };
        commands[y] = .{
            .box = box,
            .data = data_at(@intCast(y)),
            .kind = .{ .rectangle = .{ .color = theme.rgba(token) } },
        };
        data[y] = .{ .color = token };
    }
    const text_box: ymui.metrics.Rect = .{ .x = 2, .width = 1, .height = 1 };
    commands[tokens.len] = .{
        .box = text_box,
        .data = data_at(tokens.len),
        .kind = .{ .text = .{ .text = .{ .start = 0, .len = 1 }, .color = theme.rgba(.text) } },
    };
    data[tokens.len] = .{ .color = .text };
    var buffer: Buffer = try .init(gpa, 4, tokens.len);
    defer buffer.deinit(gpa);
    paint.paint(&frame_of(&commands, &data, "x"), &buffer, .{});
    // The text keeps the fill under it.
    try std.testing.expect(buffer.cell(2, 0).style.mods.selection);
    try std.testing.expect(!buffer.cell(0, 1).style.mods.selection);
    for ([_]diff.Depth{ .truecolor, .palette_256, .palette_16, .none }) |depth| {
        const selection = diff.resolve(buffer.cell(0, 0).style, depth);
        const under_text = diff.resolve(buffer.cell(2, 0).style, depth);
        try expectEqual(selection.bg, under_text.bg);
        try expectEqual(selection.mods.reverse, under_text.mods.reverse);
        for (1..tokens.len) |y| {
            const other = diff.resolve(buffer.cell(0, @intCast(y)).style, depth);
            errdefer std.debug.print("{t} against {t}\n", .{ depth, tokens[y] });
            try std.testing.expect(!selection.eql(other));
        }
    }
    // 16 colors: reverse video in the terminal's own colors; truecolor keeps the fill.
    const sixteen = diff.resolve(buffer.cell(0, 0).style, .palette_16);
    try std.testing.expect(sixteen.mods.reverse);
    try expectEqual(Color.default, sixteen.bg);
    try expectEqual(Color.default, diff.resolve(buffer.cell(2, 0).style, .palette_16).fg);
    const truecolor = diff.resolve(buffer.cell(0, 0).style, .truecolor);
    try std.testing.expect(!truecolor.mods.reverse);
    try expectEqual(rgb(theme.rgba(.selection)), truecolor.bg);
}

test "tui renderer: the gallery through the terminal model, then a change" {
    var run: ModelRun = undefined;
    try run.init(80, 24);
    defer run.deinit();
    var screen: ymui.gallery.Gallery = .{};
    try run.frame(&screen);
    const first = run.r.last.bytes;
    try std.testing.expect(first > 0);
    screen.wrap = !screen.wrap;
    try run.frame(&screen);
    try std.testing.expect(run.r.last.bytes > 0);
    try std.testing.expect(run.r.last.bytes < first);
    try run.frame(&screen);
    try expectEqual(0, run.r.last.bytes);
}
