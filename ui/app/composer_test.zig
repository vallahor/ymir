//! The composer through the ymui testing renderer, in both metric sets: new lines with
//! Shift+Enter and Alt+Enter, Enter as a send intent, a paste as one edit, the history with Up
//! and Down, a refused send with its reason, Escape as an interrupt while a turn runs, and Tab
//! through the panes.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const Metrics = ymui.Metrics;
const App = app_file.App;
const gpa = testing.allocator;

const cells: Metrics = .cells(100, 12);
const pixels: Metrics = .pixels(.{ .width = 900, .height = 300 }, 1);

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .idle },
};

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("testdata/" ++ name), actual);
}

/// The app with one open session and the keys in the composer.
fn composer_app(app: *App) !void {
    app.* = .init(gpa);
    errdefer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_alpha");
    app.focus = .composer;
}

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,

    fn init(screen: *Screen, frame_metrics: Metrics) !void {
        try composer_app(&screen.app);
        errdefer screen.app.deinit();
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, frame_metrics);
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }
};

/// Three lines typed with Shift+Enter and Alt+Enter, then a refused send with its reason.
fn composer_frames(
    frame_metrics: Metrics,
    comptime lines_golden: []const u8,
    comptime refused_golden: []const u8,
) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const t = &screen.t;
    try t.write_text("Fix the");
    try t.press_key(.enter, .{ .shift = true });
    try t.write_text("parser");
    try t.press_key(.enter, .{ .alt = true });
    try t.write_text("now");
    try screen.settle();
    try testing.expectEqualStrings("Fix the\nparser\nnow", screen.app.composer.text());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try expect_golden(lines_golden, t.recorded());

    // Enter asks for the send; the text stays until the server takes it.
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent{ .submit = .queue }, screen.app.take_intent());
    try testing.expectEqualStrings("Fix the\nparser\nnow", screen.app.composer.text());
    var remote: ymir_client.client.RemoteError = .{ .kind = .conflict };
    const message = "a command runs";
    @memcpy(remote.message_buffer[0..message.len], message);
    remote.message_len = message.len;
    screen.app.composer.refused(&remote);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("notice") != null);
    try expect_golden(refused_golden, t.recorded());
}

test "app composer: a growing editor leaves the footer and the bottom edge in place" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const ctx = screen.ctx;
    const card = ctx.box_of(ctx.find_tag("prompt_card").?).?;
    const footer = ctx.box_of(ctx.find_tag("composer_footer").?).?;
    const editor = ctx.box_of(ctx.find_tag("prompt").?).?;
    try screen.t.paste("one\ntwo\nthree\nfour\nfive");
    try screen.settle();
    const grown = ctx.box_of(ctx.find_tag("prompt_card").?).?;
    const input = ctx.box_of(ctx.find_tag("prompt").?).?;
    try testing.expect(grown.y < card.y);
    try testing.expect(input.height > editor.height);
    try testing.expectEqual(card.y + card.height, grown.y + grown.height);
    try testing.expectEqual(footer, ctx.box_of(ctx.find_tag("composer_footer").?).?);
    try testing.expectEqual(footer.y, input.y + input.height);
}

test "app composer: a soft wrap grows the editor up to the pane limit" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const ctx = screen.ctx;
    const first = ctx.box_of(ctx.find_tag("prompt").?).?;
    const footer = ctx.box_of(ctx.find_tag("composer_footer").?).?;
    const words: [500]u8 = @splat('w');
    try screen.t.paste(&words);
    try screen.settle();
    try testing.expectEqualStrings(&words, screen.app.composer.text());
    const grown = ctx.box_of(ctx.find_tag("prompt").?).?;
    try testing.expect(grown.height > first.height);
    try testing.expect(grown.height <= pixels.size.height * 0.30);
    try testing.expectEqual(footer, ctx.box_of(ctx.find_tag("composer_footer").?).?);
}

test "app composer: new lines and a refused send, in cells" {
    try composer_frames(cells, "composer_lines_cells.txt", "composer_refused_cells.txt");
}

test "app composer: new lines and a refused send, in pixels" {
    try composer_frames(pixels, "composer_lines_pixels.txt", "composer_refused_pixels.txt");
}

test "prompt footer: only a named model has a chip" {
    for ([_]Metrics{ cells, pixels }) |metrics| {
        var screen: Screen = .{};
        try screen.init(metrics);
        defer screen.deinit();
        try testing.expect(screen.ctx.find_tag("model") == null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "no model") == null);
        try testing.expect(screen.ctx.find_tag("access") != null);
        screen.app.take_setting(.{ .key = "model", .value = .{ .string = "fake/one" } });
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("model") != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "fake/one ▾") != null);
    }
}

test "status row and prompt footer: chips open their lists; send and stop use the session" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.take_setting(.{ .key = "model", .value = .{ .string = "claude-sonnet-4-5" } });
    app.take_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
    app.take_setting(.{ .key = "sandbox", .value = .{ .string = "on" } });
    app.status.set_stats(.{
        .context_tokens = 132_000,
        .context_window = 1_000_000,
        .input = 4500,
        .output = 1_100_000,
        .cost = 1.67,
    });
    app.status.weekly_percent = 61;
    try app.palette.fill(gpa, .{}, .{ .models = &.{.{ .provider = "test", .id = "one" }} }, &.{});
    try screen.settle();
    try expect_golden("prompt_footer_cells.txt", screen.t.recorded());
    const model_only = "claude-sonnet-4-5 ▾";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), model_only) != null);
    app.take_setting(.{ .key = "thinking", .value = .{ .string = "high" } });
    try screen.settle();
    const model_with_thinking = "claude-sonnet-4-5 · high ▾";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), model_with_thinking) != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Balanced") == null);
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(.models, app.palette.level);
    try screen.t.click_tag(screen.ctx, "palette_selected");
    try screen.settle();
    const model = app.take_intent().write_setting;
    try testing.expectEqualStrings("test/one", app.palette.write_of(model).?.value.string);
    try screen.t.click_tag(screen.ctx, "access");
    try screen.settle();
    try testing.expectEqual(.access, app.palette.level);
    try screen.t.press_key(.up, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const sandbox = app.palette.write_of(app.take_intent().write_setting).?;
    try testing.expectEqualStrings("sandbox", sandbox.key);
    try testing.expectEqualStrings("off", sandbox.value.string);
    app.take_setting(.{ .key = "sandbox", .value = sandbox.value });
    try testing.expectEqualStrings("Auto", app.status.access_label());
    try screen.t.click_tag(screen.ctx, "send");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    app.composer.set_text("go");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "send");
    try screen.settle();
    try testing.expectEqual(app_file.Intent{ .submit = .queue }, app.take_intent());
    app.composer.sent(false);
    app.timeline.turn_status = .running;
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "stop");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.interrupt, app.take_intent());
}

test "app composer: a paste is one edit with its new lines" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    try screen.t.write_text("see: ");
    try screen.t.paste("line one\nline two");
    try screen.settle();
    try testing.expectEqualStrings("see: line one\nline two", screen.app.composer.text());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}

/// The open session's user messages: a blank one and a repeat do not join the history.
const history_json =
    \\{"snapshot_seq":4,"session":{"id":"s_alpha","status":"idle","last_seq":4},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"first"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"ok"}},
    \\  {"id":"i_3","kind":"user_message","status":"completed","data":{"text":"  "}},
    \\  {"id":"i_4","kind":"user_message","status":"completed","data":{"text":"second\nline "}},
    \\  {"id":"i_5","kind":"user_message","status":"completed","data":{"text":"second\nline"}}
    \\ ]}
;

test "app composer: Up and Down step the history from the edge lines" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, history_json, .{
        .ignore_unknown_fields = true,
    });
    try app.timeline.load(arena, snapshot);
    try screen.t.write_text("draft");
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    // The caret is at the end of the recalled text: Up moves to its first line, then the
    // next Up recalls the older text.
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("first", app.composer.text());
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("draft", app.composer.text());

    // Escape gives the draft back; an edit of a history entry keeps the edit.
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline", app.composer.text());
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqualStrings("draft", app.composer.text());
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try screen.t.write_text("!");
    try screen.settle();
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqualStrings("second\nline!", app.composer.text());
    try testing.expectEqual(null, app.composer.history_cursor);
}

test "app composer: each session keeps its draft when another one opens" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("for alpha");
    try screen.settle();
    try app.set_current("s_beta");
    try screen.settle();
    try testing.expectEqualStrings("", app.composer.text());
    try screen.t.write_text("x");
    try screen.t.push(
        .{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .super = true } } },
    );
    try screen.settle();
    try testing.expectEqualStrings("", app.composer.text());
    try app.set_current("s_alpha");
    try screen.settle();
    try testing.expectEqualStrings("for alpha", app.composer.text());
    // The restored draft starts a new undo history.
    try screen.t.push(
        .{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .super = true } } },
    );
    try screen.settle();
    try testing.expectEqualStrings("for alpha", app.composer.text());
}

test "app composer: Escape interrupts only a running turn, after a selection is gone" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());

    app.timeline.turn_status = .running;
    try screen.t.write_text("ab");
    try screen.t.press_key(.left, .{ .shift = true });
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    // The first Escape drops the selection.
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(app_file.Intent.interrupt, app.take_intent());
}

test "paste origin: edits in one frame, undo, redo and a saved draft retain the route" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const t = &screen.t;
    const composer = &screen.app.composer;
    try t.paste("! example");
    try t.write_text(" text");
    try screen.settle();
    try testing.expectEqual(null, composer.shell());
    try screen.app.set_current("s_beta");
    try screen.settle();
    try screen.app.set_current("s_alpha");
    try screen.settle();
    try testing.expectEqualStrings("! example text", composer.text());
    try testing.expectEqual(null, composer.shell());

    const select_all: ymui.event.Key = .{
        .code = .codepoint,
        .codepoint = 'a',
        .mods = .{ .super = true },
    };
    try t.push(.{ .key = select_all });
    try t.paste("! replaced");
    try t.push(.{ .key = select_all });
    try t.write_text("!");
    try t.paste(" example");
    try screen.settle();
    try testing.expectEqualStrings("! example", composer.text());
    try testing.expectEqual(.sandboxed, composer.shell().?);

    // Replace identical bytes. Undo and redo must restore their origins, not guess from text.
    try t.push(.{ .key = select_all });
    try t.paste("! example");
    try screen.settle();
    try testing.expectEqual(null, composer.shell());
    for ([_]bool{ false, true }) |redo| {
        try t.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'z',
            .mods = .{ .super = true, .shift = redo },
        } });
        try screen.settle();
        try testing.expectEqualStrings("! example", composer.text());
        if (redo) {
            try testing.expectEqual(null, composer.shell());
        } else {
            try testing.expectEqual(.sandboxed, composer.shell().?);
        }
    }

    // A pasted second mark cannot promote the typed mark to bypass mode.
    try t.push(.{ .key = select_all });
    try t.write_text("!");
    try t.paste("! example");
    try screen.settle();
    try testing.expectEqualStrings("!! example", composer.text());
    try testing.expectEqual(null, composer.shell());
}

test "shell exclusion: draft discard, switch, Tab, click and F6 in both clients" {
    for ([_]Metrics{ cells, pixels }) |metrics| {
        var screen: Screen = .{};
        try screen.init(metrics);
        defer screen.deinit();
        const app = &screen.app;
        const t = &screen.t;
        try testing.expect(screen.ctx.find_tag("shell_exclude") == null);
        try t.press_key(.f6, .{});
        try screen.settle();
        try testing.expectEqualStrings("", app.composer.text());
        try testing.expectEqual(app_file.Intent.none, app.take_intent());

        try t.write_text("!draft");
        try screen.settle();
        try testing.expect(!app.composer.exclude);
        try t.press_key(.f6, .{});
        try screen.settle();
        try testing.expect(app.composer.exclude);
        try testing.expectEqualStrings("!draft", app.composer.text());
        try testing.expectEqual(app_file.Intent.none, app.take_intent());
        try t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(screen.ctx.find_tag("shell_exclude").?, screen.ctx.focus);
        try t.press_key(.enter, .{});
        try screen.settle();
        try testing.expect(!app.composer.exclude);
        try testing.expectEqual(app_file.Intent.none, app.take_intent());
        try t.click_tag(screen.ctx, "shell_exclude");
        try screen.settle();
        try testing.expect(app.composer.exclude);
        try app.set_current("s_beta");
        try screen.settle();
        try testing.expect(!app.composer.exclude);
        try app.set_current("s_alpha");
        try screen.settle();
        try testing.expectEqualStrings("!draft", app.composer.text());
        try testing.expect(!app.composer.exclude);

        // Replace the whole selection with another shell line in a single input batch.
        try t.click_tag(screen.ctx, "prompt");
        try t.press_key(.f6, .{});
        try screen.settle();
        try testing.expect(app.composer.exclude);
        try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'a', .mods = .{
            .ctrl = true,
        } } });
        try t.write_text("!!another");
        try screen.settle();
        try testing.expectEqualStrings("!!another", app.composer.text());
        try testing.expect(!app.composer.exclude);
        try t.press_key(.f6, .{});
        try screen.settle();
        try testing.expect(app.composer.exclude);
        try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'a', .mods = .{
            .ctrl = true,
        } } });
        try t.press_key(.backspace, .{});
        try screen.settle();
        try testing.expect(!app.composer.exclude);
        try testing.expect(screen.ctx.find_tag("shell_exclude") == null);
    }
}

test "app composer: Tab goes from the sidebar to the timeline, to the composer, and back" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.focus = .sidebar;
    const order = [_]app_file.Pane{ .timeline, .composer, .sidebar };
    for (order) |expected| {
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(expected, app.focus);
    }
    // In the composer `n` is text, not a new session.
    try screen.t.press_key(.tab, .{});
    try screen.t.press_key(.tab, .{});
    try screen.t.type_char('n');
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try testing.expectEqualStrings("n", app.composer.text());
}
