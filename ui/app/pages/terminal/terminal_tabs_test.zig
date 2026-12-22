const std = @import("std");
const titan = @import("titan");
const TerminalTabs = @import("TerminalTabs.zig");
const testing = std.testing;
const gpa = testing.allocator;

const Screen = struct {
    tabs: TerminalTabs = .{},
    ctx: *titan.Context,
    t: titan.testing.Testing,

    fn init(screen: *Screen, scale: f32) !void {
        screen.tabs = .{};
        try screen.tabs.open();
        const first = screen.tabs.active().?;
        first.state = .running;
        first.screen = try gpa.dupe(u8, "one two\nthree");
        errdefer screen.tabs.deinit(gpa);
        screen.ctx = try titan.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, scale));
        errdefer screen.t.deinit();
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.tabs.deinit(gpa);
    }

    pub fn run(screen: *Screen, ctx: *titan.Context) !void {
        try screen.tabs.input(ctx, gpa);
        try screen.tabs.draw(ctx, gpa, true);
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, screen);
    }

    fn tab(screen: *Screen) *TerminalTabs.Tab {
        return screen.tabs.active().?;
    }

    fn right_click(screen: *Screen, point: titan.metrics.Point) !void {
        for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
            try screen.t.push(.{ .mouse = .{
                .button = .right,
                .action = action,
                .position = point,
            } });
        }
        try screen.settle();
    }

    fn output(screen: *Screen) titan.metrics.Rect {
        return screen.ctx.box_of(screen.ctx.find_tag("terminal_output").?).?;
    }

    fn menu(screen: *Screen) ?titan.metrics.Rect {
        const id = screen.ctx.find_tag("terminal_menu") orelse return null;
        return screen.ctx.box_of(id);
    }

    fn pick(screen: *Screen, tag: []const u8) !void {
        try screen.t.click_tag(screen.ctx, tag);
        try screen.settle();
    }
};

// no reference test: the user asked for the edit menu in the terminal (2026-12-04, lesson 203)
test "terminal: a right click opens the edit menu at the pointer, inside the window" {
    for ([_]f32{ 1, 2 }) |scale| {
        var screen: Screen = undefined;
        try screen.init(scale);
        defer screen.deinit();
        const box = screen.output();
        const point: titan.metrics.Point = .{ .x = @floor(box.x + 30), .y = @floor(box.y + 20) };
        try screen.right_click(point);
        const card = screen.menu() orelse return error.TagNotFound;
        try testing.expectEqual(point.x, card.x);
        try testing.expectEqual(point.y, card.y);
        for ([_][]const u8{ "Cut", "Copy", "Paste", "Select All" }) |label| {
            try testing.expect(std.mem.find(u8, screen.t.recorded(), label) != null);
        }
        try screen.t.press_key(.escape, .{});
        try screen.settle();
        try testing.expect(screen.menu() == null);
        const window = screen.ctx.metrics.size;
        const corner: titan.metrics.Point = .{
            .x = @floor(box.x + box.width - 2),
            .y = @floor(box.y + box.height - 2),
        };
        try screen.right_click(corner);
        const clamped = screen.menu() orelse return error.TagNotFound;
        try testing.expect(clamped.x >= 0 and clamped.y >= 0);
        try testing.expect(clamped.x + clamped.width <= window.width);
        try testing.expect(clamped.y + clamped.height <= window.height);
        try testing.expectEqualStrings("", screen.tab().input.items);
    }
}

test "terminal: the edit menu copies the selection, selects all and pastes to the pty" {
    var screen: Screen = undefined;
    try screen.init(1);
    defer screen.deinit();
    const box = screen.output();
    const point: titan.metrics.Point = .{ .x = @floor(box.x + 30), .y = @floor(box.y + 20) };
    screen.tab().anchor = 4;
    screen.tab().caret = 7;
    try screen.right_click(point);
    try screen.pick("field_copy");
    try testing.expectEqualStrings("two", screen.t.clipboard_text());
    try testing.expect(screen.menu() == null);

    // The output is read-only: Cut stays shown, cannot be picked and leaves the clipboard.
    try screen.t.clipboard_set("ls -la\n");
    try screen.right_click(point);
    try screen.pick("field_cut");
    try testing.expect(screen.menu() != null);
    try testing.expectEqualStrings("ls -la\n", screen.t.clipboard_text());
    try screen.pick("field_paste");
    try testing.expectEqualStrings("ls -la\n", screen.tab().input.items);
    try testing.expect(screen.menu() == null);

    try screen.right_click(point);
    try screen.pick("field_select_all");
    try screen.right_click(point);
    try screen.pick("field_copy");
    try testing.expectEqualStrings("one two\nthree", screen.t.clipboard_text());
}

test "terminal: Ctrl and Cmd with Backspace and Delete send the shell's kill keys" {
    var screen: Screen = undefined;
    try screen.init(1);
    defer screen.deinit();
    const Case = struct {
        code: titan.event.KeyCode,
        mods: titan.event.Modifiers,
        bytes: []const u8,
    };
    for ([_]Case{
        .{ .code = .backspace, .mods = .{}, .bytes = "\x7f" },
        .{ .code = .backspace, .mods = .{ .ctrl = true }, .bytes = "\x1b\x7f" },
        .{ .code = .backspace, .mods = .{ .super = true }, .bytes = "\x15" },
        .{ .code = .delete, .mods = .{}, .bytes = "\x1b[3~" },
        .{ .code = .delete, .mods = .{ .ctrl = true }, .bytes = "\x1bd" },
        .{ .code = .delete, .mods = .{ .super = true }, .bytes = "\x0b" },
    }) |case| {
        screen.tab().input.clearRetainingCapacity();
        try screen.t.press_key(case.code, case.mods);
        try screen.settle();
        try testing.expectEqualSlices(u8, case.bytes, screen.tab().input.items);
    }
}

test "terminal: first unlaid frame leaves grid null and settled frame computes real size" {
    const Error = titan.context.Error || std.mem.Allocator.Error;
    const Host = struct {
        tabs: TerminalTabs = .{},
        pub fn run(self: *@This(), c: *titan.Context) Error!void {
            try self.tabs.draw(c, gpa, true);
        }
    };
    var host: Host = .{};
    defer host.tabs.deinit(gpa);
    try host.tabs.open();
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    const first_frame = try titan.renderer.run_frame(ctx, &t, &host);
    try testing.expectEqual(@as(?TerminalTabs.Grid, null), host.tabs.active().?.grid);
    try testing.expect(first_frame.refresh != null);

    _ = try t.settle(ctx, &host);
    const grid = host.tabs.active().?.grid orelse return error.TestUnexpectedResult;
    try testing.expect(grid.columns > 2);
    try testing.expect(grid.rows > 1);
}

test "terminal: Cmd+F opens search, steps matches without PTY input, and Esc closes" {
    var screen: Screen = undefined;
    try screen.init(1);
    defer screen.deinit();
    gpa.free(screen.tab().screen.?);
    screen.tab().screen = try gpa.dupe(u8, "error: first\nok line\nERROR: second\nerror: third");
    try screen.settle();

    // Cmd+F opens and focuses the find bar; typing goes to the query, never to PTY input.
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'f',
        .mods = .{ .super = true },
    } });
    try screen.settle();
    try testing.expect(screen.tab().find.shown);
    try testing.expect(screen.ctx.find_tag("terminal_find") != null);

    screen.tab().input.clearRetainingCapacity();
    try screen.t.write_text("error");
    try screen.settle();
    try testing.expectEqualStrings("", screen.tab().input.items);
    try testing.expectEqualStrings("error", screen.tab().find.query_text());
    try testing.expectEqual(@as(u32, 3), screen.tab().find.count);
    try testing.expectEqual(@as(u32, 0), screen.tab().find.current);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "1 of 3") != null);

    // Enter advances to next match; Shift+Enter steps back.
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(@as(u32, 1), screen.tab().find.current);
    try testing.expectEqualStrings("", screen.tab().input.items);

    try screen.t.press_key(.enter, .{ .shift = true });
    try screen.settle();
    try testing.expectEqual(@as(u32, 0), screen.tab().find.current);

    // Esc closes the find bar and returns keyboard input to the terminal.
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.tab().find.shown);
    try testing.expect(screen.ctx.find_tag("terminal_find") == null);

    try screen.t.write_text("ls");
    try screen.settle();
    try testing.expectEqualStrings("ls", screen.tab().input.items);
}
/// "line 0" to "line 199". All lines but the last `shown` are above the screen of the shell.
fn fill_history(screen: *Screen, shown: u32) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (0..200) |i| {
        if (i > 0) try out.writer.writeByte('\n');
        try out.writer.print("line {d}", .{i});
    }
    const tab = screen.tab();
    gpa.free(tab.screen.?);
    tab.screen = null;
    tab.screen = try out.toOwnedSlice();
    tab.history = 200 - shown;
    screen.ctx.refresh(@src());
    try screen.settle();
}

fn drawn(screen: *Screen, text: []const u8) bool {
    return std.mem.find(u8, screen.t.recorded(), text) != null;
}

// no reference test: docs/design/gui-audit/work.md WORK-05
test "terminal: the wheel shows earlier output, and typing goes back to the end" {
    var screen: Screen = undefined;
    try screen.init(1);
    defer screen.deinit();
    try fill_history(&screen, screen.tab().grid.?.rows);
    try testing.expect(drawn(&screen, "\"line 199\""));
    try testing.expect(!drawn(&screen, "\"line 0\""));

    const box = screen.output();
    const middle: titan.metrics.Point = .{ .x = box.x + 30, .y = box.y + box.height / 2 };
    try screen.t.push(.{ .wheel = .{ .position = middle, .delta = .{ .x = 0, .y = -500 } } });
    try screen.settle();
    try testing.expect(drawn(&screen, "\"line 0\""));
    try testing.expect(!drawn(&screen, "\"line 199\""));

    try screen.t.write_text("l");
    try screen.settle();
    try testing.expect(drawn(&screen, "\"line 199\""));
}

// no reference test: docs/design/gui-audit/work.md WORK-06 and WORK-04
test "terminal: find shows a match above the screen, and a press selects the row under it" {
    var screen: Screen = undefined;
    try screen.init(1);
    defer screen.deinit();
    try fill_history(&screen, screen.tab().grid.?.rows);
    try screen.t.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'f',
        .mods = .{ .super = true },
    } });
    try screen.settle();
    try screen.t.write_text("line 42");
    try screen.settle();
    try testing.expectEqual(1, screen.tab().find.count);
    try testing.expect(drawn(&screen, "\"line 42\""));

    // The press goes to the place where the frame drew the line.
    const frame = screen.t.recorded();
    const at = std.mem.findLast(u8, frame, "\"line 42\"").?;
    const start = std.mem.findScalarLast(u8, frame[0..at], '\n').? + 1;
    var words = std.mem.tokenizeAny(u8, frame[start..at], " ,");
    try testing.expectEqualStrings("text", words.next().?);
    const x = try std.fmt.parseFloat(f32, words.next().?);
    const y = try std.fmt.parseFloat(f32, words.next().?);
    try screen.t.click(.{ .x = x + 1, .y = y + 4 });
    try screen.settle();
    const text = screen.tab().screen.?;
    try testing.expectEqual(std.mem.find(u8, text, "line 42").?, screen.tab().caret);

    // The bar takes its own presses.
    try screen.pick("terminal_find_x");
    try testing.expect(!screen.tab().find.shown);
}

// no reference test: docs/design/gui-audit/work.md WORK-21
test "terminal: Restart shell opens a new shell in the place of the ended one" {
    var screen: Screen = undefined;
    try screen.init(1);
    defer screen.deinit();
    try testing.expect(screen.ctx.find_tag("terminal_restart") == null);
    const ended = screen.tab().id;
    screen.tab().state = .{ .exited = 3 };
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.pick("terminal_restart");
    try testing.expect(screen.tab().id != ended);
    try testing.expectEqual(.opening, std.meta.activeTag(screen.tab().state));
    try testing.expectEqual(null, screen.tab().screen);
    try testing.expect(screen.tab().grid != null);
    try testing.expect(screen.ctx.find_tag("terminal_restart") == null);
}
