//! The popups and the status row through the ymui testing renderer, in both metric sets: the
//! card of an approval and of a select dialog (a trap with its keys), the `/` palette with its
//! levels and Escape back, the `@` file list, the tag of a shell line, and the status row with
//! the spinner that stops when the terminal loses the focus, and its model with a "no key" mark.
//! The theme picker: its filter, its preview, Escape back to the theme in force and Enter.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const card_file = @import("card.zig");
const status_file = @import("status.zig");
const palette_file = @import("palette.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const Metrics = ymui.Metrics;
const App = app_file.App;
const Intent = app_file.Intent;
const gpa = testing.allocator;

const cells: Metrics = .cells(100, 20);
const pixels: Metrics = .pixels(.{ .width = 900, .height = 500 }, 1);

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .idle },
};

const APPROVAL =
    \\{"seq":1,"session":"s_alpha","type":"request.opened","data":{"request":"r_1",
    \\"session":"s_alpha","kind":"tool","reason":"bash: rm -rf build",
    \\"available_decisions":["once","session","deny"]}}
;

const SELECT =
    \\{"seq":1,"session":"s_alpha","type":"request.opened","data":{"request":"r_2",
    \\"session":"s_alpha","kind":"select","title":"Pick a branch","options":["main","dev"]}}
;

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("testdata/" ++ name), actual);
}

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,
    arena: std.heap.ArenaAllocator = undefined,

    /// The app with one open session and the keys in the composer.
    fn init(screen: *Screen, frame_metrics: Metrics) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&sessions);
        try screen.app.set_current("s_alpha");
        screen.app.focus = .composer;
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, frame_metrics);
        screen.arena = .init(gpa);
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn deinit(screen: *Screen) void {
        screen.arena.deinit();
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    /// An event line of the server into the timeline.
    fn apply(screen: *Screen, line: []const u8) !void {
        const arena = screen.arena.allocator();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const event = try std.json.parseFromSliceLeaky(wire.Event, arena, line, options);
        _ = try screen.app.timeline.apply(arena, event);
    }

    /// The `decision` of `request/respond` for the answer the frame asked for.
    fn decision(screen: *Screen, intent: Intent) !wire.Value {
        const answer = switch (intent) {
            .respond => |answer| answer,
            else => return error.TestUnexpectedResult,
        };
        const index = screen.app.timeline.find(screen.app.card.request()).?;
        const view = screen.app.timeline.row(index);
        return card_file.decision_json(screen.arena.allocator(), &screen.app.card, view, answer);
    }
};

/// An approval card over the frame: it takes the keys, and `y` answers once.
fn approval_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    try screen.apply(APPROVAL);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("card_body") != null);
    try testing.expect(screen.ctx.find_tag("card_reason") != null);
    try expect_golden(golden, screen.t.recorded());

    // The trap: a key the card does not know goes nowhere else.
    try screen.t.type_char('x');
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("", screen.app.composer.text());
    try testing.expectEqual(app_file.Pane.composer, screen.app.focus);
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    try screen.t.type_char('y');
    try screen.settle();
    const intent = screen.app.take_intent();
    try testing.expectEqual(Intent{ .respond = .{ .decision = .once } }, intent);
    try testing.expectEqualStrings("once", (try screen.decision(intent)).string);
}

test "app card: an approval traps the keys and y answers once, in cells" {
    try approval_frames(cells, "card_approval_cells.txt");
}

test "app card: an approval traps the keys and y answers once, in pixels" {
    try approval_frames(pixels, "card_approval_pixels.txt");
}

test "app card: a key the request does not offer is no answer; n denies" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    try screen.apply(APPROVAL);
    try screen.settle();
    // `p` (the project) is not in the request's decisions.
    try screen.t.type_char('p');
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.t.type_char('n');
    try screen.settle();
    try testing.expectEqual(Intent{ .respond = .{ .decision = .deny } }, screen.app.take_intent());
}

/// A select dialog in the frame's flow: `2` picks the second option, Escape cancels.
fn select_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    screen.app.popup_style = .flow;
    try screen.apply(SELECT);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("card_body") != null);
    try expect_golden(golden, screen.t.recorded());

    try screen.t.type_char('2');
    try screen.settle();
    const picked = screen.app.take_intent();
    try testing.expectEqual(Intent{ .respond = .{ .option = 1 } }, picked);
    const value = try screen.decision(picked);
    try testing.expectEqualStrings("dev", value.object.get("value").?.string);

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    const cancelled = screen.app.take_intent();
    try testing.expectEqual(Intent{ .respond = .cancelled }, cancelled);
    try testing.expect((try screen.decision(cancelled)).object.get("cancelled").?.bool);
}

test "app card: a select dialog in the flow, 2 picks, Escape cancels, in cells" {
    try select_frames(cells, "card_select_flow_cells.txt");
}

test "app card: a select dialog in the flow, 2 picks, Escape cancels, in pixels" {
    try select_frames(pixels, "card_select_flow_pixels.txt");
}

/// `/` opens the palette; Enter opens the settings and a setting's values; Escape goes back one
/// level at a time; a value is a `settings/write` intent, and the palette closes.
fn palette_frames(
    frame_metrics: Metrics,
    comptime root_golden: []const u8,
    comptime values_golden: []const u8,
) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    const t = &screen.t;
    try t.type_char('/');
    try screen.settle();
    try testing.expect(app.palette.shown);
    try testing.expectEqualStrings("", app.composer.text());
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    try app.palette.fill(gpa, .{
        .commands = &.{.{ .name = "review", .description = "Review the diff" }},
    }, .{
        .models = &.{.{ .provider = "fake", .id = "m", .name = "Fake" }},
    }, &.{});
    try screen.settle();
    try expect_golden(root_golden, t.recorded());

    try t.write_text("set");
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.settings, app.palette.level);
    try t.write_text("search");
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.values, app.palette.level);
    try testing.expect(screen.ctx.find_tag("palette_selected") != null);
    try expect_golden(values_golden, t.recorded());

    // Escape: the values, then the settings with their filter and row, then the top.
    const search = status_file.setting_index("search").?;
    try t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(.settings, app.palette.level);
    try testing.expectEqualStrings("search", app.palette.filter());
    try testing.expectEqual(0, app.palette.cursor);
    try t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(.root, app.palette.level);
    try testing.expect(app.palette.shown);
    try t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqual(Intent.none, app.take_intent());

    // Again, down to the settings row and to a value: Enter writes it, and the palette closes.
    try t.type_char('/');
    try t.press_key(.down, .{});
    try t.press_key(.enter, .{});
    try t.write_text("sea");
    try t.press_key(.enter, .{});
    try t.press_key(.down, .{});
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqual(.root, app.palette.level);
    const chosen: Intent = .{ .write_setting = .{ .setting = .{ .setting = search, .value = 1 } } };
    try testing.expectEqual(chosen, app.take_intent());
}

test "app palette: levels, Escape back one level, a setting's value, in cells" {
    try palette_frames(cells, "palette_root_cells.txt", "palette_values_cells.txt");
}

test "app palette: levels, Escape back one level, a setting's value, in pixels" {
    try palette_frames(pixels, "palette_root_pixels.txt", "palette_values_pixels.txt");
}

test "app palette: Up and Down wrap at the ends; a changed filter puts the cursor on the first row" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{ .commands = &.{.{ .name = "review" }} }, .{}, &.{});
    try screen.t.type_char('/');
    try screen.settle();
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    const last: u32 = @intCast(app.palette.rows(&app.status, &buffer).len - 1);
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqual(last, app.palette.cursor);
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqual(0, app.palette.cursor);
    try screen.t.press_key(.down, .{});
    try screen.t.write_text("se");
    try screen.settle();
    try testing.expectEqual(0, app.palette.cursor);
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.backspace, .{});
    try screen.settle();
    try testing.expectEqual(0, app.palette.cursor);
}

test "app palette: a command goes into the composer; / in a typed text is text" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{ .commands = &.{.{ .name = "review" }} }, .{}, &.{});
    try screen.t.type_char('/');
    try screen.t.write_text("rev");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqualStrings("/review ", app.composer.text());
    try testing.expectEqual(Intent.none, app.take_intent());
    try screen.t.type_char('/');
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqualStrings("/review /", app.composer.text());
}

test "app palette: with no model listed the models level says to type provider/id; Enter writes it" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{}, &.{});
    try screen.t.type_char('/');
    try screen.t.write_text("model");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.models, app.palette.level);
    const no_model = @import("palette.zig").NO_MODEL_TEXT;
    try testing.expect(std.mem.find(u8, screen.t.recorded(), no_model) != null);
    try screen.t.write_text("anthropic/claude-x");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqual(Intent{ .write_setting = .typed }, app.take_intent());
    try testing.expectEqualStrings("anthropic/claude-x", app.palette.typed());
}

test "app palette: Enter on a boolean asks for one write at its scope; the palette closes" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    const settings = [_]wire.SettingSchema{
        .{ .key = "auto_download", .type = .boolean, .scopes = &.{ .global, .project } },
    };
    try app.palette.fill(gpa, .{}, .{}, &settings);
    try screen.t.type_char('/');
    try screen.t.write_text("auto");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    const toggle: palette_file.Chosen = .{ .toggle = .{ .entry = 0, .on = true } };
    try testing.expectEqual(Intent{ .write_setting = toggle }, app.take_intent());
    try testing.expectEqual(Intent.none, app.take_intent());
    const write = app.palette.write_of(toggle).?;
    try testing.expectEqualStrings("auto_download", write.key);
    try testing.expectEqual(wire.WriteScope.project, write.scope);
    // The written value shows beside the key; Enter on it again turns it off.
    app.take_setting("auto_download", .{ .bool = true });
    try screen.t.type_char('/');
    try screen.t.write_text("auto");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const off: palette_file.Chosen = .{ .toggle = .{ .entry = 0, .on = false } };
    try testing.expectEqual(Intent{ .write_setting = off }, app.take_intent());
}

/// `/theme` and Enter: the themes, with the cursor on the theme in force. The palette asks for
/// its lists first.
fn open_themes(screen: *Screen) !void {
    try screen.t.type_char('/');
    try screen.t.write_text("theme");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.themes, screen.app.palette.level);
    try testing.expectEqual(Intent.palette_load, screen.app.take_intent());
}

fn background(screen: *const Screen) ymui.command.Rgba {
    return screen.ctx.options.theme.rgba(.background);
}

fn background_of(id: ymui.themes.ThemeId) ymui.command.Rgba {
    return ymui.themes.theme(id).colors.get(.background);
}

test "app themes: /theme shows the chip and the placeholder; the filter keeps names in any case" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try open_themes(&screen);
    try testing.expect(screen.ctx.find_tag("theme_chip") != null);
    try testing.expect(screen.ctx.find_tag("theme_placeholder") != null);
    const recorded = screen.t.recorded();
    try testing.expect(std.mem.find(u8, recorded, palette_file.THEME_PLACEHOLDER) != null);
    // A window does not list the terminal's colors. The theme in force is marked, under the
    // cursor.
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    const listed = app.palette.rows(&app.status, &buffer);
    try testing.expectEqual(std.enums.values(ymui.themes.ThemeId).len - 1, listed.len);
    try testing.expectEqualStrings("Targino", listed[0].label);
    try testing.expectEqualStrings("Catppuccin Mocha", listed[1].label);
    try testing.expect(!listed[0].marked);
    try testing.expect(listed[1].marked);
    try testing.expectEqual(1, app.palette.cursor);
    try screen.t.write_text("MOCHA");
    try screen.settle();
    const kept = app.palette.rows(&app.status, &buffer);
    try testing.expectEqual(1, kept.len);
    try testing.expectEqualStrings("Catppuccin Mocha", kept[0].label);
    try testing.expect(screen.ctx.find_tag("theme_placeholder") == null);
    try screen.t.press_key(.backspace, .{});
    try screen.t.write_text("x");
    try screen.settle();
    try testing.expectEqual(0, app.palette.rows(&app.status, &buffer).len);
}

test "app themes: an arrow shows the theme at once; Escape shows the theme in force again" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try open_themes(&screen);
    try testing.expectEqual(background_of(.catppuccin_mocha), background(&screen));
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqual(background_of(.targino), background(&screen));
    // A filter with no match previews nothing.
    try screen.t.write_text("zz");
    try screen.settle();
    try testing.expectEqual(background_of(.catppuccin_mocha), background(&screen));
    try screen.t.press_key(.backspace, .{});
    try screen.t.press_key(.backspace, .{});
    try screen.settle();
    try testing.expectEqual(background_of(.targino), background(&screen));
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(.root, app.palette.level);
    try testing.expectEqual(background_of(.catppuccin_mocha), background(&screen));
    try testing.expectEqual(Intent.none, app.take_intent());
}

test "app themes: Enter writes the theme; the server's value keeps it" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try open_themes(&screen);
    try screen.t.press_key(.up, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    const targino = @backingInt(ymui.themes.ThemeId.targino);
    const setting: palette_file.Chosen = .{
        .setting = .{ .setting = status_file.THEME_SETTING, .value = targino },
    };
    try testing.expectEqual(Intent{ .write_setting = setting }, app.take_intent());
    const theme_setting = &status_file.SETTINGS[status_file.THEME_SETTING];
    app.take_setting("theme", status_file.value_json(theme_setting, targino));
    try screen.settle();
    try testing.expectEqual(ymui.themes.ThemeId.targino, app.status.theme());
    try testing.expectEqual(background_of(.targino), background(&screen));
    try testing.expectEqualStrings("", app.composer.notice());
}

test "app themes: the settings open the picker; Escape goes back to the theme setting" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.type_char('/');
    try screen.t.write_text("set");
    try screen.t.press_key(.enter, .{});
    try screen.t.write_text("theme");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.themes, app.palette.level);
    try testing.expect(screen.ctx.find_tag("theme_chip") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(.settings, app.palette.level);
    try testing.expectEqualStrings("theme", app.palette.filter());
    try testing.expectEqual(0, app.palette.cursor);
}

test "app themes: a theme this front end does not list shows the default and a notice" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.take_setting("theme", .{ .string = "nope" });
    try screen.settle();
    try testing.expectEqual(ymui.themes.ThemeId.catppuccin_mocha, app.status.theme());
    const unknown = "theme nope is not a theme here: Catppuccin Mocha shows";
    try testing.expectEqualStrings(unknown, app.composer.notice());
    // A window has no terminal colors.
    app.take_setting("theme", .{ .string = "terminal" });
    try screen.settle();
    try testing.expectEqual(ymui.themes.ThemeId.catppuccin_mocha, app.status.theme());
    const terminal = "theme terminal is not a theme here: Catppuccin Mocha shows";
    try testing.expectEqualStrings(terminal, app.composer.notice());
    try testing.expectEqual(background_of(.catppuccin_mocha), background(&screen));
    // A terminal has them; its default is its own colors.
    app.status.host = .terminal;
    try testing.expectEqual(ymui.themes.ThemeId.terminal, app.status.theme());
    app.take_setting("theme", .{ .string = "nope" });
    try testing.expectEqual(ymui.themes.ThemeId.terminal, app.status.theme());
    app.take_setting("theme", .{ .string = "targino" });
    try testing.expectEqual(ymui.themes.ThemeId.targino, app.status.theme());
}

/// The `@` word asks for files; the list shows over the composer and Tab puts the path after
/// the `@`.
fn finder_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("see @sr");
    try screen.settle();
    try testing.expectEqual(Intent.find_files, app.take_intent());
    try testing.expectEqualStrings("sr", app.finder.query());
    app.finder.asked = true;
    try app.finder.set_paths(gpa, &.{ "src/main.zig", "src/app.zig" });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("finder_selected") != null);
    try expect_golden(golden, screen.t.recorded());
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    // The path keeps the `@`: the prompt names a file.
    try testing.expectEqualStrings("see @src/app.zig ", app.composer.text());
    try testing.expectEqual(app_file.Pane.composer, app.focus);
}

test "app finder: the @ word lists files and Tab picks one, in cells" {
    try finder_frames(cells, "finder_cells.txt");
}

test "app finder: the @ word lists files and Tab picks one, in pixels" {
    try finder_frames(pixels, "finder_pixels.txt");
}

/// `!!cmd` shows its tag before Enter; Enter asks for the send.
fn shell_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("!!ls -la");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("shell_tag") != null);
    try testing.expectEqual(.bypass, app.composer.shell().?);
    try testing.expectEqualStrings("ls -la", app.composer.shell_command());
    try expect_golden(golden, screen.t.recorded());
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.submit, app.take_intent());
}

test "app shell line: !! shows its tag before Enter, in cells" {
    try shell_frames(cells, "shell_cells.txt");
}

test "app shell line: !! shows its tag before Enter, in pixels" {
    try shell_frames(pixels, "shell_pixels.txt");
}

/// The status row of a running turn; the spinner stops while the terminal has no focus.
fn status_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    app.status.set_setting("model", .{ .string = "fake/m" });
    app.status.set_setting("mode", .{ .string = "ask" });
    app.status.update_stats(.{ .context_tokens = 12_345, .context_window = 200_000, .cost = 0.5 });
    app.timeline.turn_status = .running;
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("spinner") != null);
    try testing.expect(screen.ctx.find_tag("status_mode") != null);
    try expect_golden(golden, screen.t.recorded());
    try screen.t.push(.focus_lost);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("spinner") == null);
    try screen.t.push(.focus_gained);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("spinner") != null);
    app.timeline.turn_status = .completed;
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("spinner") == null);
}

test "app status: model, mode, tokens, cost; the spinner needs the focus, in cells" {
    try status_frames(cells, "status_running_cells.txt");
}

test "app status: model, mode, tokens, cost; the spinner needs the focus, in pixels" {
    try status_frames(pixels, "status_running_pixels.txt");
}

test "app status: the chosen model shows; one the agent cannot run gets a no key mark" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    // No model: the row says so, with no mark.
    try screen.settle();
    const t = &screen.t;
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "\"no model\" tag=status_model") != null);
    try testing.expect(screen.ctx.find_tag("status_no_key") == null);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const no_key = "{\"model\":{\"id\":\"x\",\"provider\":\"anthropic\",\"x-ymir/usable\":false}}";
    const runs = "{\"model\":{\"id\":\"default\",\"provider\":\"claude-code\"}}";
    app.status.set_setting("model", .{ .string = "anthropic/x" });
    const no_key_state = try std.json.parseFromSliceLeaky(wire.Value, arena, no_key, .{});
    app.status.set_setting("x-ymir/state", no_key_state);
    try screen.settle();
    const model = "\"anthropic/x\" tag=status_model";
    try testing.expect(std.mem.indexOf(u8, t.recorded(), model) != null);
    const mark = "color=warning \"no key\" tag=status_no_key";
    try testing.expect(std.mem.indexOf(u8, t.recorded(), mark) != null);

    // Claude Code before its first turn: its default model, with no mark.
    app.status.set_setting("model", .{ .string = "claude-code/default" });
    const runs_state = try std.json.parseFromSliceLeaky(wire.Value, arena, runs, .{});
    app.status.set_setting("x-ymir/state", runs_state);
    try screen.settle();
    const default_model = "\"claude-code/default\" tag=status_model";
    try testing.expect(std.mem.indexOf(u8, t.recorded(), default_model) != null);
    try testing.expect(screen.ctx.find_tag("status_no_key") == null);
}
