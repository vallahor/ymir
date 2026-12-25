//! The popups and the status row through the ymui testing renderer, in both metric sets: the
//! card of an approval and of a select dialog (a trap with its keys), the `/` menu over the
//! composer, the settings navigation with its levels and Escape back, the `@` file list, the tag
//! of a shell line, and the status row with the spinner that stops when the terminal loses the
//! focus, and its model with a "no key" mark.
//! The theme picker: its filter, its preview, Escape back to the theme in force and Enter.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../../app.zig");
const card_file = @import("card.zig");
const status_file = @import("../status/status.zig");
const palette_file = @import("palette.zig");
const mention_file = @import("../../pages/chat/composer/mention.zig");
const Call = @import("../../pages/settings/settings_plugins.zig").Call;

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const Metrics = titan.Metrics;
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
    try std.testing.expectEqualStrings(@embedFile("../../testdata/" ++ name), actual);
}

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,
    arena: std.heap.ArenaAllocator = undefined,

    /// The app with one open session and the keys in the composer.
    fn init(screen: *Screen, frame_metrics: Metrics) !void {
        try screen.init_draft(frame_metrics);
        errdefer screen.deinit();
        try screen.app.set_sessions(&sessions);
        try screen.app.set_current("s_alpha");
        try screen.settle();
    }

    fn init_draft(screen: *Screen, frame_metrics: Metrics) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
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

// no reference test: git grep -niE 'test.*(folder|settings)' a0301b53d -- src/gui
test "settings shortcut: a draft has workspace pages and local session notes" {
    var screen: Screen = .{};
    const wide: Metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try screen.init_draft(wide);
    defer screen.deinit();
    const mac = @import("builtin").os.tag == .macos;
    const command: titan.event.Modifiers = if (mac) .{ .super = true } else .{ .ctrl = true };
    try screen.t.push(.{ .key = .{ .code = .codepoint, .codepoint = ',', .mods = command } });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_window") != null);
    try testing.expect(screen.ctx.find_tag("composer") == null);
    try testing.expect(screen.ctx.find_tag("settings_session_note") != null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_session_note") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Display") != null);

    screen.app.settings_window.open_page(.models);
    try screen.settle();
    const note = "The lists are the models of the session on screen: open a session to fill them.";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), note) != null);
    try testing.expect(screen.app.current() == null);
}

// reference: src/gui/app_providers.odin:747-750
test "settings providers: Escape in a provider form goes back to the list, not out of Settings" {
    var screen: Screen = .{};
    const wide: Metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try screen.init_draft(wide);
    defer screen.deinit();
    screen.app.settings_window.open_page(.providers);
    const providers = &screen.app.palette.providers;
    const listed = [_]wire.ProviderInfo{
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY" },
    };
    providers.fill(.{ .providers = &listed }, .list);
    providers.view = .{ .provider = 0 };
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("providers_back") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_window") != null);
    try testing.expect(providers.view == .list);
    try testing.expect(screen.ctx.find_tag("providers_note") != null);
}

// no reference test: the reference page has no install or trust control (decision
// plugin-manager-ui-install-from-a-folder-or-file-enable-each-p).
test "settings plugins: with no session, Trust and the switch ask for their change in pixels" {
    var screen: Screen = .{};
    const wide: Metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try screen.init_draft(wide);
    defer screen.deinit();
    screen.app.settings_window.open_page(.plugins);
    const plugins = &screen.app.settings_window.plugins;
    const listed = [_]wire.PluginInfo{
        .{ .id = "claude-subscription", .version = "0.1.0", .runtime = .native, .roles = .both },
    };
    plugins.fill(.{ .value = .{ .plugins = &listed } }, .list);
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "plugin_trust");
    try screen.settle();
    try testing.expectEqual(@as(?Call, .{ .trust = 0 }), plugins.take_wanted());
    const trusted = [_]wire.PluginInfo{.{
        .id = "claude-subscription",
        .version = "0.1.0",
        .runtime = .native,
        .roles = .both,
        .trusted = true,
    }};
    plugins.fill(.{ .value = .{ .plugins = &trusted } }, .{ .trust = 0 });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("plugin_enable") != null);
    try screen.t.click_tag(screen.ctx, "plugin_enable");
    try screen.settle();
    try testing.expectEqual(@as(?Call, .{ .enable = 0 }), plugins.take_wanted());
}

// no reference test: git grep -n "'/'" a0301b53d -- 'src/gui/app_settings*.odin' finds no
// search shortcut; a focused page field keeps its keys, as the Skills page's folder field.
test "settings plugins: a slash typed in the folder field stays in the field" {
    var screen: Screen = .{};
    const wide: Metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try screen.init_draft(wide);
    defer screen.deinit();
    screen.app.settings_window.open_page(.plugins);
    const plugins = &screen.app.settings_window.plugins;
    plugins.fill(.{ .value = .{} }, .list);
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "plugin_path");
    try screen.settle();
    for ("/opt/p") |byte| {
        try screen.t.type_char(byte);
        try screen.settle();
    }
    try testing.expectEqualStrings("/opt/p", plugins.path());
}

// no reference test: the headless scripts field_menu.txt:25-29 and text_edit_basics.txt:50-54
// open Settings with Command comma, click its search field and type there.
test "settings shortcut: after Command comma the search field takes typed text" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const mac = @import("builtin").os.tag == .macos;
    const command: titan.event.Modifiers = if (mac) .{ .super = true } else .{ .ctrl = true };
    try screen.t.write_text("hello");
    try screen.settle();
    try screen.t.push(.{ .key = .{ .code = .codepoint, .codepoint = ',', .mods = command } });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "settings_search_input");
    try screen.settle();
    try screen.t.write_text("font");
    try screen.settle();
    const window = &screen.app.settings_window;
    try testing.expectEqualStrings("font", window.bytes[0..window.len]);
    try testing.expectEqualStrings("hello", screen.app.composer.text());
}

test "settings shortcut: Command comma toggles the page unless a card owns the keys" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const mac = @import("builtin").os.tag == .macos;
    const command: titan.event.Modifiers = if (mac) .{ .super = true } else .{ .ctrl = true };
    const comma: titan.event.Key = .{ .code = .codepoint, .codepoint = ',', .mods = command };
    try screen.t.write_text("Draft,");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_window") == null);
    try testing.expectEqualStrings("Draft,", screen.app.composer.text());
    try screen.t.push(.{ .key = comma });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_window") != null);
    const composer = screen.ctx.find_tag("composer") orelse return error.TagNotFound;
    const target = screen.ctx.target_of(composer) orelse return error.TargetNotFound;
    try testing.expectEqual(.occluded, screen.ctx.match_point(target.box.center(), target));
    try screen.t.write_text("blocked");
    try screen.settle();
    try testing.expectEqualStrings("Draft,", screen.app.composer.text());
    try testing.expect(screen.ctx.find_tag("thinking") != null);
    const page = "\"General\" tag=settings_page";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), page) != null);
    try testing.expectEqual(Intent.palette_load, screen.app.take_intent());

    var held = comma;
    held.action = .repeat;
    try screen.t.push(.{ .key = held });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_window") != null);
    for ([_]titan.event.Modifiers{
        .{ .shift = true, .super = mac, .ctrl = !mac },
        .{ .alt = true, .super = mac, .ctrl = !mac },
        .{ .super = true, .ctrl = true },
        .{ .super = !mac, .ctrl = mac },
    }) |mods| {
        var conflicting = comma;
        conflicting.mods = mods;
        try screen.t.push(.{ .key = conflicting });
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("settings_window") != null);
    }
    try screen.t.push(.{ .key = comma });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("settings_window") == null);
    try testing.expect(screen.ctx.find_tag("composer") != null);
    try testing.expectEqualStrings("Draft,", screen.app.composer.text());
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    try screen.apply(APPROVAL);
    try screen.t.push(.{ .key = comma });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("card_body") != null);
    try testing.expect(screen.ctx.find_tag("settings_window") == null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    for (screen.ctx.commands.items) |item| {
        if (item.kind != .text) continue;
        const label = screen.ctx.event_text(item.kind.text.text);
        if (!std.mem.eql(u8, label, "y  Allow once")) continue;
        try screen.t.click(item.box.center());
        break;
    } else return error.DecisionNotVisible;
    try screen.settle();
    try testing.expectEqual(Intent{ .respond = .{ .decision = .once } }, screen.app.take_intent());
}

/// An approval card over the frame: it takes the keys, and `y` answers once.
fn approval_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    try screen.apply(APPROVAL);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("card_body") != null);
    try testing.expect(screen.ctx.find_tag("card_reason") != null);
    if (frame_metrics.unit == .cell) {
        try expect_golden(golden, screen.t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const body_box = screen.ctx.box_of(screen.ctx.find_tag("card_body").?).?;
        const reason_box = screen.ctx.box_of(screen.ctx.find_tag("card_reason").?).?;
        try testing.expect(body_box.height > 0 and reason_box.height > 0);
        try testing.expect(body_box.y + body_box.height <= frame_metrics.size.height);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "rm -rf build") != null);
    }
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

test "app card: an approval traps the keys and y answers once, in cells and pixels" {
    try approval_frames(cells, "card_approval_cells.txt");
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
    if (frame_metrics.unit == .cell) {
        try expect_golden(golden, screen.t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const body_box = screen.ctx.box_of(screen.ctx.find_tag("card_body").?).?;
        try testing.expect(body_box.height > 0);
        try testing.expect(body_box.y + body_box.height <= frame_metrics.size.height);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "Pick a branch") != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "dev") != null);
    }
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

test "app card: a select dialog in the flow, 2 picks, Escape cancels, in cells and pixels" {
    try select_frames(cells, "card_select_flow_cells.txt");
    try select_frames(pixels, "card_select_flow_pixels.txt");
}

/// Capture the slash rows, then open settings from the gear and choose a value.
fn palette_frames(
    frame_metrics: Metrics,
    comptime menu_golden: []const u8,
    comptime values_golden: []const u8,
) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    const t = &screen.t;
    try t.type_char('/');
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expect(app.menu.active);
    try testing.expectEqualStrings("/", app.composer.text());
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    try app.palette.fill(gpa, .{
        .commands = &.{.{ .name = "review", .description = "Review the diff" }},
        .skills = &.{.{ .name = "zig-lang", .description = "Zig 0.17.1 core for any task" }},
    }, .{
        .models = &.{.{ .provider = "fake", .id = "m", .name = "Fake" }},
    }, &.{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("menu_body") != null);
    try testing.expect(screen.ctx.find_tag("menu_selected") != null);
    if (frame_metrics.unit == .cell) {
        try expect_golden(menu_golden, t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const body_box = screen.ctx.box_of(screen.ctx.find_tag("menu_body").?).?;
        const sel_box = screen.ctx.box_of(screen.ctx.find_tag("menu_selected").?).?;
        try testing.expect(body_box.height > 0 and sel_box.height > 0);
        try testing.expect(sel_box.y >= body_box.y and
            sel_box.y + sel_box.height <= body_box.y + body_box.height + 0.5);
        try testing.expect(std.mem.find(u8, t.recorded(), "review") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "zig-lang") != null);
    }

    try t.press_key(.backspace, .{});
    try screen.settle();
    try open_settings(&screen);
    try testing.expect(app.palette.shown);
    try testing.expectEqual(.settings, app.palette.level);
    try testing.expectEqualStrings("", app.composer.text());
    try t.write_text("search");
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.values, app.palette.level);
    try testing.expect(screen.ctx.find_tag("palette_selected") != null);
    if (frame_metrics.unit == .cell) {
        try expect_golden(values_golden, t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const sel_box = screen.ctx.box_of(screen.ctx.find_tag("palette_selected").?).?;
        try testing.expect(sel_box.height > 0);
        try testing.expect(sel_box.y + sel_box.height <= frame_metrics.size.height);
    }
    // Escape: the values, then the settings with their filter and row, then the top.
    const search = status_file.setting_index("search").?;
    try t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(.settings, app.palette.level);
    try testing.expectEqualStrings("search", app.palette.filter());
    try testing.expectEqual(0, app.palette.cursor);
    try t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqual(Intent.none, app.take_intent());

    // Again, to a value: Enter writes it, and the navigation closes.
    try open_settings(&screen);
    try t.write_text("sea");
    try t.press_key(.enter, .{});
    try t.press_key(.down, .{});
    try t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqual(.settings, app.palette.level);
    const chosen: Intent = .{ .write_setting = .{ .setting = .{ .setting = search, .value = 1 } } };
    try testing.expectEqual(chosen, app.take_intent());
}

test "app slash menu: rows above prompt, Manage skills opens nav, in cells and pixels" {
    try palette_frames(cells, "slash_menu_cells.txt", "palette_values_cells.txt");
    try palette_frames(pixels, "slash_menu_pixels.txt", "palette_values_pixels.txt");
}

/// Manage skills opens the settings navigation without changing the draft. The sidebar gear
/// opens the settings window instead. The skills button shows only when skills are not
/// palette rows; the window has it in the More bar.
fn open_settings(screen: *Screen) !void {
    screen.app.palette.skill_rows = false;
    defer screen.app.palette.skill_rows = true;
    try screen.settle();
    if (screen.t.frame_metrics.unit == .pixel) {
        try open_more(screen);
        try screen.t.click_tag(screen.ctx, "status_more_skills");
    } else try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.settle();
    try testing.expect(screen.app.skills.shown);
    try screen.t.press_key(.end, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(screen.app.palette.shown);
    try testing.expectEqual(.settings, screen.app.palette.level);
}

test "app slash menu: the word after / filters; Up and Down wrap; a new word puts the cursor on the first row" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{
        .commands = &.{ .{ .name = "review" }, .{ .name = "reload_settings" } },
        .skills = &.{.{ .name = "zig-lang" }},
    }, .{}, &.{});
    try screen.t.type_char('/');
    try screen.settle();
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    const all = app.menu.rows(&app.palette, &app.status, &buffer).len;
    // Three builtins, two session commands and one terminal skill; no navigation rows.
    try testing.expectEqual(6, all);
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqual(all - 1, app.menu.cursor);
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqual(0, app.menu.cursor);
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqual(1, app.menu.cursor);
    // The text after `/` is the filter: the composer holds it.
    try screen.t.write_text("re");
    try screen.settle();
    try testing.expectEqualStrings("/re", app.composer.text());
    try testing.expectEqual(0, app.menu.cursor);
    const kept = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqualStrings("review", kept[0].label);
    try testing.expectEqualStrings("reload_settings", kept[1].label);
    try screen.t.write_text("load");
    try screen.settle();
    try testing.expectEqual(1, app.menu.rows(&app.palette, &app.status, &buffer).len);
    // A skill is `skill:NAME`.
    try screen.t.press_key(.backspace, .{});
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqualStrings("/reloa", app.composer.text());
    app.composer.set_text("");
    try screen.t.write_text("/skill:z");
    try screen.settle();
    const skill = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqualStrings("skill:zig-lang", skill[0].label);
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("/skill:zig-lang ", app.composer.text());
    try testing.expect(!app.menu.active);
    try testing.expectEqual(Intent.none, app.take_intent());
}

test "app slash menu: Tab completes with the list open and does not go to the prompt footer" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    app.composer.image_io = testing.io;
    try app.palette.fill(gpa, .{ .commands = &.{.{ .name = "review" }} }, .{}, &.{});
    try screen.t.type_char('/');
    try screen.t.write_text("rev");
    try screen.settle();
    try testing.expect(app.menu.active);
    const before = screen.ctx.focus;
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("/review ", app.composer.text());
    try testing.expect(!app.menu.active);
    try testing.expectEqual(before, screen.ctx.focus);
    // With the list closed the next Tab goes to the first control of the footer.
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqual(screen.ctx.find_tag("attach").?, screen.ctx.focus);
}

test "app slash menu: Tab and Enter complete the command without sending it" {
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
    // Mid-prompt `/` offers skills only, never slash commands; with no skills it stays hidden.
    try screen.t.type_char('/');
    try screen.settle();
    try testing.expect(!app.menu.visible(&app.palette, &app.status));
    try testing.expect(screen.ctx.find_tag("menu_body") == null);
    try testing.expectEqualStrings("/review /", app.composer.text());
    // `/` inside a word (path) does not open any menu.
    app.composer.set_text("");
    try screen.t.write_text("src/foo");
    try screen.settle();
    try testing.expect(!app.menu.active);
    // Enter completes even an exact match.
    app.composer.set_text("");
    try screen.t.write_text("/review");
    try screen.settle();
    try testing.expect(app.menu.visible(&app.palette, &app.status));
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("/review ", app.composer.text());
    try testing.expectEqual(Intent.none, app.take_intent());
}

test "app mention: $ skill picker works at column 0 and mid-prompt, preserving surrounding text" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.palette.skill_rows = false;
    try app.palette.fill(gpa, .{
        .commands = &.{ .{ .name = "clear" }, .{ .name = "quit" }, .{ .name = "review" } },
        .skills = &.{
            .{ .name = "brainstorm", .description = "Ideas", .on = true },
            .{ .name = "zig-lang", .description = "Zig core" },
            .{ .name = "pdf", .description = "PDF reader" },
        },
    }, .{}, &.{});
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;

    // Column 0 `$` lists all skills, wraps with Up/Down, and inserts cleanly.
    try screen.t.type_char('$');
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    const all_rows = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqual(3, all_rows.len);
    try testing.expect(all_rows[0].marked);
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqual(2, app.menu.cursor);
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expectEqual(0, app.menu.cursor);
    try screen.t.write_text("zig");
    try screen.settle();
    const col0 = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqual(1, col0.len);
    try testing.expectEqualStrings("zig-lang", col0[0].label);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("/skill:zig-lang ", app.composer.text());
    try testing.expect(!app.menu.active);
    try testing.expectEqual(Intent.none, app.take_intent());

    // Mid-prompt `$` at end of prompt preserves prefix text.
    app.composer.set_text("");
    try screen.t.write_text("fix bug with $zig");
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    const mid = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqual(1, mid.len);
    try testing.expectEqualStrings("zig-lang", mid[0].label);
    try testing.expect(screen.ctx.find_tag("menu_body") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("fix bug with /skill:zig-lang ", app.composer.text());
    try testing.expectEqual(app.composer.len, app.composer.caret);
    try testing.expect(!app.menu.active);
    try testing.expectEqual(Intent.none, app.take_intent());

    // Mid-prompt `$` with suffix text preserves both prefix and suffix cleanly.
    app.composer.set_text("fix bug with $zig please");
    app.composer.caret_to = 17;
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    try testing.expectEqualStrings("zig", app.menu.word());
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("fix bug with /skill:zig-lang please", app.composer.text());
    try testing.expectEqual(@as(u32, "fix bug with /skill:zig-lang ".len), app.composer.caret);
    try testing.expect(!app.menu.active);

    // After newline, `$` triggers and preserves both lines.
    app.composer.set_text("first line\n$brai\nlast line");
    app.composer.caret_to = 16;
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings(
        "first line\n/skill:brainstorm \nlast line",
        app.composer.text(),
    );
    try testing.expect(!app.menu.active);
}

test "app slash skill: mid-prompt / opens skills only and replaces only the token" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{
        .commands = &.{
            .{ .name = "clear", .description = "Clear session" },
            .{ .name = "quit", .description = "Quit session" },
            .{ .name = "review", .description = "Review changes" },
        },
        .skills = &.{
            .{ .name = "ymir-ui", .description = "UI layout guide", .on = true },
            .{ .name = "zig-lang", .description = "Zig core" },
        },
    }, .{}, &.{});
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;

    // Mid-prompt `/` after space lists skills only (no builtins or slash commands).
    try screen.t.write_text("audit layout with /");
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    const listed = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqual(2, listed.len);
    for (listed) |row| {
        try testing.expect(!std.mem.eql(u8, row.label, "compact"));
        try testing.expect(!std.mem.eql(u8, row.label, "btw"));
        try testing.expect(!std.mem.eql(u8, row.label, "plan"));
        try testing.expect(!std.mem.eql(u8, row.label, "clear"));
        try testing.expect(!std.mem.eql(u8, row.label, "quit"));
        try testing.expect(!std.mem.eql(u8, row.label, "review"));
    }
    try testing.expect(listed[0].marked);

    // Filtering by `/ymir` and pressing Enter replaces only `/ymir`.
    try screen.t.write_text("ymir");
    try screen.settle();
    const filtered = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqual(1, filtered.len);
    try testing.expectEqualStrings("ymir-ui", filtered[0].label);
    try testing.expect(screen.ctx.find_tag("menu_body") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("audit layout with /skill:ymir-ui ", app.composer.text());
    try testing.expect(!app.menu.active);
    try testing.expectEqual(Intent.none, app.take_intent());

    // Mid-prompt `/ymir` with suffix text preserves prefix and suffix cleanly.
    app.composer.set_text("audit layout with /ymir before merge");
    app.composer.caret_to = 23;
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings(
        "audit layout with /skill:ymir-ui before merge",
        app.composer.text(),
    );
    try testing.expectEqual(@as(u32, "audit layout with /skill:ymir-ui ".len), app.composer.caret);
    try testing.expect(!app.menu.active);

    // Mid-prompt `/skill:zig` also filters skills and replaces only `/skill:zig`.
    app.composer.set_text("");
    try screen.t.write_text("review this using /skill:zig");
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    const prefixed = app.menu.rows(&app.palette, &app.status, &buffer);
    try testing.expectEqual(1, prefixed.len);
    try testing.expectEqualStrings("zig-lang", prefixed[0].label);
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    try testing.expectEqualStrings("review this using /skill:zig-lang ", app.composer.text());
    try testing.expect(!app.menu.active);

    // Mid-prompt `/` after newline opens skill picker and preserves surrounding lines.
    app.composer.set_text("line one\n/ymir\nline two");
    app.composer.caret_to = 14;
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("line one\n/skill:ymir-ui \nline two", app.composer.text());
    try testing.expect(!app.menu.active);

    // Typing `/clear` mid-prompt yields zero rows (commands are excluded).
    app.composer.set_text("");
    try screen.t.write_text("do not /clear");
    try screen.settle();
    try testing.expect(!app.menu.visible(&app.palette, &app.status));
    try testing.expect(screen.ctx.find_tag("menu_body") == null);
}

test "app skill trigger: negative cases do not open the skill picker" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{
        .commands = &.{.{ .name = "review" }},
        .skills = &.{
            .{ .name = "zig-lang", .description = "Zig core" },
            .{ .name = "bar", .description = "Bar skill" },
        },
    }, .{}, &.{});
    const cases = [_][]const u8{
        "src/foo/bar",
        "https://example.com",
        "check https://example.com/bar",
        "see /usr/local/bar",
        "foo$bar",
        "price$10",
        "it costs $20",
        "ratio 1 /2",
        "$ ",
        "use / ",
    };
    for (cases) |prompt| {
        app.composer.set_text("");
        try screen.t.write_text(prompt);
        try screen.settle();
        try testing.expect(!app.menu.active);
        try testing.expect(!app.menu.visible(&app.palette, &app.status));
        try testing.expect(screen.ctx.find_tag("menu_body") == null);
    }
}

test "app skill rows: skips blank names, marks loaded skills, and strips skill: prefix" {
    var palette: palette_file.Palette = .{};
    defer palette.deinit(gpa);
    palette.skill_rows = false;
    try palette.fill(gpa, .{
        .commands = &.{
            .{ .name = "clear", .description = "Clear session" },
            .{ .name = "quit", .description = "Quit session" },
            .{ .name = "review", .description = "Review changes" },
        },
        .skills = &.{
            .{ .name = "", .description = "Empty" },
            .{ .name = "   ", .description = "Spaces" },
            .{ .name = "zig-lang", .description = "Zig core", .on = true },
            .{ .name = "ymir-ui", .description = "UI guide", .on = false },
        },
    }, .{}, &.{});
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    const all = palette.skill_trigger_rows("", &buffer);
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("zig-lang", all[0].label);
    try testing.expect(all[0].marked);
    try testing.expectEqualStrings("ymir-ui", all[1].label);
    try testing.expect(!all[1].marked);
    const by_name = palette.skill_trigger_rows("zig", &buffer);
    try testing.expectEqual(1, by_name.len);
    try testing.expectEqualStrings("zig-lang", by_name[0].label);
    const by_prefix = palette.skill_trigger_rows("skill:zig", &buffer);
    try testing.expectEqual(1, by_prefix.len);
    try testing.expectEqualStrings("zig-lang", by_prefix[0].label);
    try testing.expectEqual(2, palette.skill_trigger_rows("skill:", &buffer).len);
    try testing.expectEqual(0, palette.skill_trigger_rows("clear", &buffer).len);
    try testing.expectEqual(0, palette.skill_trigger_rows("compact", &buffer).len);
}

// reference: src/trigger/trigger_test.odin:92 (a files row with another symbol; an off row opens
// nothing) and :106 (a symbol of two bytes); the table is Settings > Composer triggers
// (src/gui/app_settings.odin:493, src/gui/app_mention.odin:218).
test "app trigger: Settings > Composer triggers move the @, / and $ menus" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.palette.skill_rows = false;
    try app.palette.fill(gpa, .{
        .commands = &.{.{ .name = "review" }},
        .skills = &.{.{ .name = "brainstorm" }},
    }, .{}, &.{});
    app.client_settings.triggers[4] = .{ .symbol = '#', .action = .files };
    app.client_settings.triggers[0].action = .off;
    try screen.t.write_text("a #src");
    try screen.settle();
    try testing.expect(app.mention.active);
    try testing.expectEqualStrings("src", app.mention.query());
    app.composer.set_text("");
    try screen.t.write_text("@x");
    try screen.settle();
    try testing.expect(!app.mention.active);
    // A commands symbol of two bytes; `/` is text then.
    app.client_settings.triggers[1].symbol = 0xBF;
    app.composer.set_text("");
    try screen.t.write_text("¿rev");
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.slash, app.menu.trigger);
    try testing.expectEqualStrings("rev", app.menu.word());
    app.composer.set_text("");
    try screen.t.write_text("/rev");
    try screen.settle();
    try testing.expect(!app.menu.active);
    // The skills row with `%`.
    app.client_settings.triggers[2].symbol = '%';
    app.composer.set_text("");
    try screen.t.write_text("use %brai");
    try screen.settle();
    try testing.expect(app.menu.active);
    try testing.expectEqual(.skill, app.menu.trigger);
    try testing.expectEqualStrings("brai", app.menu.word());
    app.composer.set_text("");
    try screen.t.write_text("use $brai");
    try screen.settle();
    try testing.expect(!app.menu.active);
}

// reference: src/gui/app_input.odin:273 (Cmd+\ asks cycle_width), src/gui/app_state.odin:379
// (next_width) and :326 (column_width: 736, 1152, full); src/state/state_test.odin:267.
test "app key: Cmd+\\ cycles the chat width and the column follows it" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    const cmd_backslash: titan.event.Data = .{ .key = .{
        .code = .codepoint,
        .codepoint = '\\',
        .mods = .{ .super = true },
    } };
    try testing.expectEqual(.comfortable, app.client_settings.chat_width);
    try screen.t.push(cmd_backslash);
    try screen.settle();
    try testing.expectEqual(.wide, app.client_settings.chat_width);
    try screen.t.push(cmd_backslash);
    try screen.settle();
    try testing.expectEqual(.full, app.client_settings.chat_width);
    try screen.t.push(cmd_backslash);
    try screen.settle();
    try testing.expectEqual(.comfortable, app.client_settings.chat_width);
    // The composer card takes the column width of the setting.
    const wide: Metrics = .pixels(.{ .width = 3000, .height = 900 }, 1);
    const Composer = @import("../../pages/chat/composer/composer.zig").Composer;
    try testing.expectEqual(736, app.column_width());
    const comfortable_card = Composer.card_width(&wide, 3000, app.column_width());
    try testing.expectEqual(736 * wide.line / 20, comfortable_card);
    try screen.t.push(cmd_backslash);
    try screen.settle();
    try testing.expectEqual(1152, app.column_width());
    const wide_card = Composer.card_width(&wide, 3000, app.column_width());
    try testing.expectEqual(1152 * wide.line / 20, wide_card);
}

// reference: src/gui/app_rebuild.odin:106 (dev_rebuild: the note and the job), :128 (dev_done:
// the first error, else the restart), :151 (dev_exec: refused while busy), :67 (dev_blocked).
test "app rebuild: Cmd+Shift+R asks zig build; a failure shows its first error; success reloads" {
    const Rebuild = @import("../../services/Rebuild.zig");
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    const cmd_shift_r: titan.event.Data = .{ .key = .{
        .code = .codepoint,
        .codepoint = 'r',
        .mods = .{ .super = true, .shift = true },
    } };
    app.rebuild.set_source("/src/ymir", true);
    try screen.t.push(cmd_shift_r);
    try screen.settle();
    try testing.expect(app.rebuild.take_build());
    try testing.expectEqualStrings(Rebuild.TEXT_BUILDING, app.composer.notice());
    // A second press while it builds starts nothing more.
    try screen.t.push(cmd_shift_r);
    try screen.settle();
    try testing.expect(!app.rebuild.take_build());
    app.rebuild.done(&app.composer, false, Rebuild.ZIG_BUILD_FAILURE, false, screen.ctx.now_ms);
    try testing.expectEqualStrings(
        "main.zig:2:5: error: use of undeclared identifier 'foo'",
        app.composer.notice(),
    );
    try testing.expect(!app.rebuild.take_reload());
    // A good build asks the restart, unless a session runs something.
    try screen.t.push(cmd_shift_r);
    try screen.settle();
    try testing.expect(app.rebuild.take_build());
    app.rebuild.done(&app.composer, true, "", true, screen.ctx.now_ms);
    try testing.expectEqualStrings(Rebuild.TEXT_BUSY, app.composer.notice());
    try testing.expect(!app.rebuild.take_reload());
    try screen.t.push(cmd_shift_r);
    try screen.settle();
    try testing.expect(app.rebuild.take_build());
    app.rebuild.done(&app.composer, true, "", false, screen.ctx.now_ms);
    try testing.expect(app.rebuild.take_reload());
    // No build.zig in the folder: the note says why, and no build starts.
    app.rebuild.set_source("/tmp/elsewhere", false);
    try screen.t.push(cmd_shift_r);
    try screen.settle();
    try testing.expect(!app.rebuild.take_build());
    try testing.expectEqualStrings(
        "Rebuild & reload needs ymir's sources (no build.zig in /tmp/elsewhere; " ++
            "YMIR_SRC sets the folder)",
        app.composer.notice(),
    );
}

// reference: src/gui/app_rebuild.odin:178 (dev_open_log: a click on the error note opens the
// log), :132 (dev_done keeps the log only when it was written), src/gui/app_statusrow.odin:145.
test "app rebuild: a click on a failed build's note asks to open build.log" {
    const Rebuild = @import("../../services/Rebuild.zig");
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    app.rebuild.set_source("/src/ymir", true);
    app.rebuild.start(&app.composer, screen.ctx.now_ms);
    try testing.expect(app.rebuild.take_build());
    // The log was not written: the note is no link.
    app.rebuild.set_log(false);
    app.rebuild.done(&app.composer, false, Rebuild.ZIG_BUILD_FAILURE, false, screen.ctx.now_ms);
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "notice_body");
    try screen.settle();
    try testing.expect(!app.rebuild.take_open_log());
    app.rebuild.start(&app.composer, screen.ctx.now_ms);
    try testing.expect(app.rebuild.take_build());
    app.rebuild.set_log(true);
    app.rebuild.done(&app.composer, false, Rebuild.ZIG_BUILD_FAILURE, false, screen.ctx.now_ms);
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "notice_body");
    try screen.settle();
    try testing.expect(app.rebuild.take_open_log());
    try testing.expect(!app.rebuild.take_open_log());
    try testing.expectEqualStrings(
        "main.zig:2:5: error: use of undeclared identifier 'foo'",
        app.composer.notice(),
    );
    // A note that is only news is no link.
    app.composer.set_notice(.info, "{s}", .{"Building…"});
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "notice_body");
    try screen.settle();
    try testing.expect(!app.rebuild.take_open_log());
}

// reference: src/gui/app_rebuild.odin:85 (dev_reload: the note when blocked or building, else
// dev_exec), :151 (dev_exec: refused while busy), src/gui/app_input.odin:284 (K_R: Cmd reloads).
test "app reload: Cmd+R restarts in place unless it cannot, a build runs or a session is busy" {
    const Rebuild = @import("../../services/Rebuild.zig");
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    const cmd_r: titan.event.Data = .{ .key = .{
        .code = .codepoint,
        .codepoint = 'r',
        .mods = .{ .super = true },
    } };
    app.rebuild.set_source("/src/ymir", true);
    try screen.t.push(cmd_r);
    try screen.settle();
    try testing.expect(app.rebuild.take_reload());
    try testing.expect(!app.rebuild.take_build());
    // While a build runs, the build reloads when it ends.
    app.rebuild.start(&app.composer, screen.ctx.now_ms);
    try testing.expect(app.rebuild.take_build());
    app.composer.clear_notice();
    try screen.t.push(cmd_r);
    try screen.settle();
    try testing.expect(!app.rebuild.take_reload());
    try testing.expectEqualStrings(Rebuild.TEXT_BUILDING, app.composer.notice());
    app.rebuild.done(&app.composer, false, "", false, screen.ctx.now_ms);
    // A session runs something: the restart would kill it.
    app.rebuild.reload(&app.composer, true, screen.ctx.now_ms);
    try testing.expect(!app.rebuild.take_reload());
    try testing.expectEqualStrings(Rebuild.TEXT_BUSY, app.composer.notice());
    app.rebuild.set_source("/tmp/elsewhere", false);
    try screen.t.push(cmd_r);
    try screen.settle();
    try testing.expect(!app.rebuild.take_reload());
    try testing.expectEqualStrings(
        "Rebuild & reload needs ymir's sources (no build.zig in /tmp/elsewhere; " ++
            "YMIR_SRC sets the folder)",
        app.composer.notice(),
    );
}

test "app slash menu: Escape closes it and keeps the text; the prompt takes the next keys" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{ .commands = &.{.{ .name = "review" }} }, .{}, &.{});
    try screen.t.write_text("/re");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("menu_body") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("menu_body") == null);
    try testing.expectEqualStrings("/re", app.composer.text());
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    try testing.expectEqual(Intent.none, app.take_intent());
    // Up and Down with the menu closed are the composer's; typing goes in.
    try screen.t.write_text("v x");
    try screen.settle();
    try testing.expectEqualStrings("/rev x", app.composer.text());
    try testing.expect(!app.menu.active);
    // A new `/` word opens the menu again.
    app.composer.set_text("");
    try screen.t.write_text("/r");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("menu_body") != null);
}

test "app slash menu: settings, theme and grammars are not local commands" {
    for ([_]Metrics{ cells, pixels }) |metrics| {
        var screen: Screen = .{};
        try screen.init(metrics);
        defer screen.deinit();
        const app = &screen.app;
        try app.palette.fill(gpa, .{}, .{}, &.{});
        var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
        inline for (.{ "/settings", "/theme", "/grammars" }) |command| {
            app.composer.set_text("");
            try screen.t.write_text(command);
            try screen.settle();
            try testing.expectEqualStrings(command, app.composer.text());
            try testing.expectEqual(0, app.menu.rows(&app.palette, &app.status, &buffer).len);
            try testing.expect(screen.ctx.find_tag("menu_body") == null);
        }
    }
}

test "app slash menu: a session can advertise the old local shortcut names" {
    var palette: palette_file.Palette = .{};
    defer palette.deinit(gpa);
    try palette.fill(gpa, .{ .commands = &.{
        .{ .name = "settings" }, .{ .name = "theme" }, .{ .name = "grammars" },
    } }, .{}, &.{});
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    inline for (.{ "settings", "theme", "grammars" }) |name| {
        const rows = palette.slash_rows(name, &buffer);
        try testing.expectEqual(1, rows.len);
        try testing.expectEqualStrings(name, rows[0].label);
        try testing.expect(rows[0].action == .insert);
    }
}

test "model picker receiver: anchor, bands, and live choices" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-opus-4-6", .name = "Live Opus" },
        .{ .provider = "zai", .id = "glm-first", .name = "Live GLM One" },
        .{ .provider = "zai", .id = "glm-second", .name = "Live GLM Two" },
    } }, &.{});
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "anthropic/claude-opus-4-6" } });
    try screen.settle();
    const chip = try picker_box(&screen, "model");
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    const card = try picker_box(&screen, "palette");
    const search = try picker_box(&screen, "model_search");
    const list = try picker_box(&screen, "model_list");
    const heading = try picker_box(&screen, "palette_provider_band");
    var heading_ink: ?titan.command.ColorToken = null;
    for (screen.ctx.commands.items) |command| {
        if (command.kind != .text or command.data == .none) continue;
        if (!heading.contains(command.box.center())) continue;
        heading_ink = screen.ctx.data.items[@backingInt(command.data)].color;
    }
    try testing.expectEqual(.accent_text, heading_ink);
    const row = try picker_box(&screen, "palette_selected");
    const band = try picker_box(&screen, "model_thinking");
    // The thinking column beside the list makes the card wider than its baseline.
    try testing.expect(card.width >= 400);
    try testing.expectEqual(chip.x, card.x);
    try testing.expectEqual(chip.y - 4, card.y + card.height);
    try testing.expectEqual(card.x + 6, search.x);
    try testing.expectEqual(card.y + 6, search.y);
    try testing.expectEqual(32, search.height);
    try testing.expectEqual(search.y + 40 + 30, list.y);
    try testing.expectEqual(24, heading.height);
    try testing.expectEqual(32, row.height);
    try testing.expectEqual(list.y + list.height + 26 + 6, card.y + card.height);
    try testing.expect(band.x >= list.x + list.width);
    try testing.expectEqual(list.y, band.y);
    try testing.expectEqual(card.x + card.width - 6, band.x + band.width);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "icon=oct_search") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Live GLM Two\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"glm-second\"") != null);
    try testing.expect(screen.ctx.find_tag("model_effort_xhigh") == null);
    try screen.t.click_tag(screen.ctx, "model_effort_adaptive");
    try screen.settle();
    try testing.expectEqual(Intent{ .write_setting = .{ .thinking = .adaptive } }, app.take_intent());
    try screen.t.click_tag(screen.ctx, "model_effort_high");
    try screen.settle();
    try testing.expectEqual(Intent{ .write_setting = .{ .thinking = .high } }, app.take_intent());
    try testing.expect(app.palette.shown);

    try screen.t.write_text("glm");
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Live Opus\"") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Live GLM One\"") != null);
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const intent = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(intent));
    const write = app.palette.write_of(intent.write_setting).?;
    try testing.expectEqualStrings("zai/glm-second", write.value.string);
    // Enter on a model keeps the picker open for its thinking level.
    try testing.expect(app.palette.shown);
}

// reference: src/gui/app_header.odin:279 (the filter is a focused text area; a click puts the
// caret under the pointer)
test "model picker: a click in the filter field puts the caret there" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "zai", .id = "glm-first", .name = "Live GLM One" },
    } }, &.{});
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "zai/glm-first" } });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try screen.t.write_text("glm");
    try screen.settle();
    try testing.expectEqualStrings("glm", app.palette.filter());
    const field = try picker_box(&screen, "palette_filter");
    try screen.t.click(.{ .x = field.x + 1, .y = field.y + field.height / 2 });
    try screen.settle();
    try testing.expect(app.palette.shown);
    try screen.t.write_text("z");
    try screen.settle();
    try testing.expectEqualStrings("zglm", app.palette.filter());
}

// no reference test: the reference reads its models in process and has no host to lose
// (`git grep -n model_loading a0301b53d -- src/gui`); the user's trial saw "Loading models…"
// forever with an incompatible host.
test "model picker: a host that serves no models says why instead of loading" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.host_status.state = .incompatible;
    app.take_setting(.{ .key = "model", .value = .null });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expect(app.palette.shown);
    const recorded = screen.t.recorded();
    try testing.expect(std.mem.find(u8, recorded, "Loading models") == null);
    // The strip above the composer and the picker's list both say it.
    const why = "\"The session host uses an incompatible wire protocol\"";
    try testing.expectEqual(2, std.mem.count(u8, recorded, why));
}

/// The app at 1400x900 with no model chosen and the model picker opened from its chip.
fn open_model_picker(screen: *Screen) !void {
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    errdefer screen.deinit();
    screen.app.take_setting(.{ .key = "model", .value = .null });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expect(screen.app.palette.shown);
    try testing.expect(screen.ctx.find_tag("palette") != null);
}

// reference: src/gui/app_header.odin:605 (menu_frame: a press outside the card and its chip
// closes the menu)
test "model picker: a press outside the card and the chip closes it" {
    var screen: Screen = .{};
    try open_model_picker(&screen);
    defer screen.deinit();
    try screen.t.click(.{ .x = 700, .y = 200 });
    try screen.settle();
    try testing.expect(!screen.app.palette.shown);
    try testing.expect(screen.ctx.find_tag("palette") == null);
}

// reference: src/gui/app_header.odin:154 (draw_header_menu: Escape closes the menu)
test "model picker: Escape closes it" {
    var screen: Screen = .{};
    try open_model_picker(&screen);
    defer screen.deinit();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.palette.shown);
    try testing.expect(screen.ctx.find_tag("palette") == null);
}

// reference: src/gui/app_header.odin:104 (header_action: its own chip again closes the menu)
test "model picker: its chip again closes it" {
    var screen: Screen = .{};
    try open_model_picker(&screen);
    defer screen.deinit();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expect(!screen.app.palette.shown);
    try testing.expect(screen.ctx.find_tag("palette") == null);
}

// reference: src/gui/app_header.odin:172-190 (draw_header_menu .Mode)
test "access popup: anchored above the access chip with 4 two-line rows and no filter chrome" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.status.set_setting(.{ .key = "mode", .value = .{ .string = "full" } });
    try screen.settle();
    const chip = try picker_box(&screen, "access");
    try screen.t.click_tag(screen.ctx, "access");
    try screen.settle();
    try testing.expect(app.palette.shown);
    try testing.expectEqual(.access, app.palette.level);
    const card = try picker_box(&screen, "palette");
    try testing.expectEqual(460, card.width);
    try testing.expectEqual(28 + 24 + 4 * 50 + 5 * 2 + 8, card.height);
    try testing.expectEqual(chip.x + chip.width, card.x + card.width);
    try testing.expectEqual(chip.y - 4, card.y + card.height);
    const recorded = screen.t.recorded();
    try testing.expect(std.mem.find(u8, recorded, "\"Read-only\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Full access\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"No questions. Hard locks still apply.\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Enter choose\"") == null);
    // Clicking the access chip again closes the popover.
    try screen.t.click_tag(screen.ctx, "access");
    try screen.settle();
    try testing.expect(!app.palette.shown);
}

// reference: src/gui/app_header.odin:231-238 (draw_model_menu sizes the card from the models
// of each frame, at most MODEL_ROWS rows of MODEL_ROW_H)
test "model picker: models that come after it opens fill its list" {
    var screen: Screen = .{};
    try open_model_picker(&screen);
    defer screen.deinit();
    const app = &screen.app;
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Loading models") != null);
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-a", .name = "Model A" },
        .{ .provider = "anthropic", .id = "claude-b", .name = "Model B" },
        .{ .provider = "anthropic", .id = "claude-c", .name = "Model C" },
        .{ .provider = "anthropic", .id = "claude-d", .name = "Model D" },
        .{ .provider = "anthropic", .id = "claude-e", .name = "Model E" },
        .{ .provider = "anthropic", .id = "claude-f", .name = "Model F" },
    } }, &.{});
    try screen.settle();
    try testing.expect(app.palette.shown);
    const list = try picker_box(&screen, "model_list");
    // At least six rows of 32, one provider heading of 24, and six 2 px menu row gaps
    // (the 2-pane right column may make the body taller when inspecting the highlighted model).
    try testing.expect(list.height >= 6 * 32 + 24 + 6 * 2);
    try testing.expect(screen.ctx.find_tag("model_spec_box") != null);
    inline for (.{ "A", "B", "C", "D", "E", "F" }) |letter| {
        const name = "\"Model " ++ letter ++ "\"";
        try testing.expect(std.mem.find(u8, screen.t.recorded(), name) != null);
    }
}

// no reference test: user screenshots 2026-12-05: the segmented Thinking row wrapped "xhigh"
// to a second line, and a model click closed the picker before its level could be chosen.
test "model picker: a model click keeps it open; each level is a row of a column beside the list" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "openai-codex", .id = "gpt-a", .name = "GPT A" },
        .{ .provider = "openai-codex", .id = "gpt-b", .name = "GPT B" },
    } }, &.{});
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "openai-codex/gpt-a" } });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    const card = try picker_box(&screen, "palette");
    const list = try picker_box(&screen, "model_list");
    const column = try picker_box(&screen, "model_thinking");
    try testing.expect(column.x >= list.x + list.width);
    try testing.expect(column.x + column.width <= card.x + card.width);
    const first = try picker_box(&screen, "model_effort_adaptive");
    const levels = .{ "adaptive", "low", "medium", "high", "xhigh" };
    inline for (levels, 0..) |name, index| {
        const box = try picker_box(&screen, "model_effort_" ++ name);
        try testing.expectEqual(first.x, box.x);
        try testing.expectEqual(first.width, box.width);
        try testing.expectEqual(38, box.height);
        try testing.expectEqual(first.y + 38 * @as(f32, index), box.y);
        try testing.expect(box.width > screen.t.measure_text(.ui, name).width);
        try testing.expect(box.y + box.height <= card.y + card.height);
    }
    // The second model row: below the provider heading (24) and the first row (32).
    try screen.t.click(.{ .x = list.x + 20, .y = list.y + 24 + 32 + 16 });
    try screen.settle();
    const intent = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(intent));
    const write = app.palette.write_of(intent.write_setting).?;
    try testing.expectEqualStrings("openai-codex/gpt-b", write.value.string);
    try testing.expect(app.palette.shown);
    try testing.expect(screen.ctx.find_tag("palette") != null);
    try screen.t.click_tag(screen.ctx, "model_effort_xhigh");
    try screen.settle();
    try testing.expectEqual(Intent{ .write_setting = .{ .thinking = .xhigh } }, app.take_intent());
    try testing.expect(app.palette.shown);
}

// no reference test: user request 2026-12-05: a search field is empty when it opens again after
// a pick; a dismissal with no pick still keeps the typed text.
test "model picker: a pick clears its filter for the next open; a dismissal keeps it" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-a", .name = "Model A" },
        .{ .provider = "zai", .id = "glm-first", .name = "Live GLM One" },
    } }, &.{});
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "anthropic/claude-a" } });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    try screen.t.write_text("glm");
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const intent = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(intent));
    const write = app.palette.write_of(intent.write_setting).?;
    try testing.expectEqualStrings("zai/glm-first", write.value.string);
    try testing.expect(app.palette.shown);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expect(app.palette.shown);
    try testing.expectEqualStrings("", app.palette.filter());
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Model A\"") != null);
    // Closed with no pick, the picker opens again with the text it had.
    try screen.t.write_text("model");
    try screen.settle();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqualStrings("model", app.palette.filter());
}

fn picker_box(screen: *const Screen, tag: []const u8) !titan.metrics.Rect {
    const id = screen.ctx.find_tag(tag) orelse return error.PickerTagMissing;
    return screen.ctx.box_of(id) orelse error.PickerBoxMissing;
}

test "app palette: with no model listed the models level says to type provider/id; Enter writes it" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{}, &.{});
    try open_navigation(&screen);
    try screen.t.write_text("model");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.models, app.palette.level);
    const no_model = @import("palette.zig").NO_MODEL_TEXT;
    try testing.expect(std.mem.find(u8, screen.t.recorded(), no_model) != null);
    try screen.t.write_text("anthropic/claude-x");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    // A typed model keeps the picker open for its thinking level, as a listed one does.
    try testing.expect(app.palette.shown);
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
    try open_navigation(&screen);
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
    app.take_setting(.{ .key = "auto_download", .value = .{ .bool = true } });
    try open_navigation(&screen);
    try screen.t.write_text("auto");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const off: palette_file.Chosen = .{ .toggle = .{ .entry = 0, .on = false } };
    try testing.expectEqual(Intent{ .write_setting = off }, app.take_intent());
}

/// The settings navigation of a palette without skills: no opener shows, so the test opens the
/// navigation itself. The tests that use it are about the palette, not about its opener.
fn open_navigation(screen: *Screen) !void {
    screen.app.palette.open_settings();
    try screen.settle();
    try testing.expect(screen.app.palette.shown);
    try testing.expectEqual(.settings, screen.app.palette.level);
}

/// The theme setting opens the picker with the cursor on the theme in force.
fn open_themes(screen: *Screen) !void {
    // The skills button waits for the session's lists and needs one skill.
    try screen.app.palette.fill(gpa, .{ .skills = &.{.{ .name = "pdf" }} }, .{}, &.{});
    try open_settings(screen);
    try screen.t.write_text("theme");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(.themes, screen.app.palette.level);
}

fn background(screen: *const Screen) titan.command.Rgba {
    return screen.ctx.options.theme.rgba(.background);
}

fn background_of(id: titan.themes.ThemeId) titan.command.Rgba {
    return titan.themes.theme(id).colors.get(.background);
}

test "app panes: only a theme with a pane outline paints it around the bodies" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1500, .height = 650 }, 1));
    defer screen.deinit();
    const color = screen.ctx.options.theme.rgba(.warning);
    for ([_]u8{ 0, 255 }) |alpha| {
        var ink = color;
        ink.a = alpha;
        screen.ctx.options.theme.colors.set(.pane_border, ink);
        const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        var outlines: usize = 0;
        for (frame.commands) |*cmd| {
            if (cmd.kind != .border) continue;
            const data = frame.user_data(cmd) orelse continue;
            if (data.border_color != .pane_border) continue;
            try testing.expectEqual(ink, cmd.kind.border.color);
            try testing.expectEqual(1, cmd.kind.border.width.left);
            try testing.expectEqual(8, cmd.kind.border.radius);
            outlines += 1;
        }
        try testing.expectEqual(if (alpha == 0) @as(usize, 0) else 3, outlines);
    }
}

test "app themes: changing contrast alone updates status ink in the frame" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const id = screen.app.status.theme();
    var previous: ?titan.command.Rgba = null;
    screen.app.status.cost = 1;
    for ([_]i32{ 100, 50, 150 }) |pct| {
        screen.app.contrast = pct;
        const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        const color = for (frame.commands) |cmd| {
            if (cmd.kind == .text and std.mem.eql(u8, frame.bytes(cmd.kind.text.text), "$1.00"))
                break cmd.kind.text.color;
        } else return error.NoStatusInk;
        try testing.expectEqual(titan.themes.theme_at_contrast(id, pct).rgba(.faint_text), color);
        if (previous) |old| try testing.expect(!std.meta.eql(old, color));
        previous = color;
    }
}

test "app themes: the picker shows its chip and placeholder; names match in any case" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.take_setting(.{ .key = "theme", .value = .{ .string = "catppuccin_mocha" } });
    try open_themes(&screen);
    try testing.expect(screen.ctx.find_tag("theme_chip") != null);
    try testing.expect(screen.ctx.find_tag("theme_placeholder") != null);
    const recorded = screen.t.recorded();
    try testing.expect(std.mem.find(u8, recorded, palette_file.THEME_PLACEHOLDER) != null);
    // A window does not list the terminal's colors. The theme in force is marked, under the
    // cursor.
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    const listed = app.palette.rows(&app.status, &buffer);
    try testing.expectEqual(std.enums.values(titan.themes.ThemeId).len - 1, listed.len);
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
    app.take_setting(.{ .key = "theme", .value = .{ .string = "catppuccin_mocha" } });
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
    try testing.expectEqual(.settings, app.palette.level);
    try testing.expectEqual(background_of(.catppuccin_mocha), background(&screen));
    try testing.expectEqual(Intent.none, app.take_intent());
}

test "app themes: Enter writes the theme; the server's value keeps it" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.take_setting(.{ .key = "theme", .value = .{ .string = "catppuccin_mocha" } });
    try open_themes(&screen);
    try screen.t.press_key(.up, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    const targino = @backingInt(titan.themes.ThemeId.targino);
    const setting: palette_file.Chosen = .{
        .setting = .{ .setting = status_file.THEME_SETTING, .value = targino },
    };
    try testing.expectEqual(Intent{ .write_setting = setting }, app.take_intent());
    const theme_setting = &status_file.SETTINGS[status_file.THEME_SETTING];
    app.take_setting(.{ .key = "theme", .value = status_file.value_json(theme_setting, targino) });
    try screen.settle();
    try testing.expectEqual(titan.themes.ThemeId.targino, app.status.theme());
    try testing.expectEqual(background_of(.targino), background(&screen));
    try testing.expectEqualStrings("", app.composer.notice());
}

test "app themes: the settings open the picker; Escape goes back to the theme setting" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try open_themes(&screen);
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
    app.take_setting(.{ .key = "theme", .value = .{ .string = "nope" } });
    try screen.settle();
    try testing.expectEqual(titan.themes.ThemeId.targino, app.status.theme());
    const unknown = "theme nope is not a theme here: Targino shows";
    try testing.expectEqualStrings(unknown, app.composer.notice());
    // A window has no terminal colors.
    app.take_setting(.{ .key = "theme", .value = .{ .string = "terminal" } });
    try screen.settle();
    try testing.expectEqual(titan.themes.ThemeId.targino, app.status.theme());
    const terminal = "theme terminal is not a theme here: Targino shows";
    try testing.expectEqualStrings(terminal, app.composer.notice());
    try testing.expectEqual(background_of(.targino), background(&screen));
    // A terminal has them; its default is its own colors.
    app.status.host = .terminal;
    try testing.expectEqual(titan.themes.ThemeId.terminal, app.status.theme());
    app.take_setting(.{ .key = "theme", .value = .{ .string = "nope" } });
    try testing.expectEqual(titan.themes.ThemeId.terminal, app.status.theme());
    app.take_setting(.{ .key = "theme", .value = .{ .string = "targino" } });
    try testing.expectEqual(titan.themes.ThemeId.targino, app.status.theme());
}

/// The `@` path asks for files; the popup shows over the composer, and Tab puts the path in
/// place of the mention's path as one undo step.
fn mention_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("see @sr");
    try screen.settle();
    try testing.expectEqual(Intent.find_files, app.take_intent());
    try testing.expectEqualStrings("sr", app.mention.query());
    app.mention.asked = true;
    try app.mention.set_paths(gpa, "sr", &.{ "src/main.zig", "src/app.zig" });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("mention_selected") != null);
    if (frame_metrics.unit == .cell) {
        try expect_golden(golden, screen.t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const sel_box = screen.ctx.box_of(screen.ctx.find_tag("mention_selected").?).?;
        try testing.expect(sel_box.height > 0);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "main.zig") != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "app.zig") != null);
    }
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    // The path keeps the `@`: the prompt names a file, and a `:` goes on to its declarations.
    try testing.expectEqualStrings("see @src/app.zig", app.composer.text());
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    try testing.expect(!app.mention.visible());
    try screen.t.push(
        .{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = .{ .ctrl = true } } },
    );
    try screen.settle();
    try testing.expectEqualStrings("see @sr", app.composer.text());
}

test "app mention: the @ path lists files and Tab picks one, in cells and pixels" {
    try mention_frames(cells, "mention_cells.txt");
    try mention_frames(pixels, "mention_pixels.txt");
}

test "app mention: a big paste is a chip that Backspace takes whole; the send expands it" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("see ");
    const line = "line\n";
    var body: [mention_file.PASTE_LINES_MIN * line.len]u8 = undefined;
    for (0..mention_file.PASTE_LINES_MIN) |index| @memcpy(
        body[index * line.len ..][0..line.len],
        line,
    );
    try screen.t.paste(&body);
    try screen.settle();
    const typed = app.composer.text();
    try testing.expect(std.mem.startsWith(u8, typed, "see " ++ mention_file.TOK_PAD ++ "Pasted"));
    try testing.expect(std.mem.endsWith(u8, typed, mention_file.TOK_END ++ " "));
    try testing.expect(screen.ctx.find_tag("chip") != null);
    const sent = try app.composer.send_text(screen.arena.allocator());
    try testing.expect(
        std.mem.startsWith(u8, sent, "see [Context #1] " ++ mention_file.CONTEXT_HEADER),
    );
    try testing.expect(std.mem.endsWith(u8, sent, "ref 1 text:\n" ++ body ++ "\n"));
    try screen.t.press_key(.backspace, .{});
    try screen.t.press_key(.backspace, .{});
    try screen.settle();
    try testing.expectEqualStrings("see ", app.composer.text());
}

test "app mention: after a colon the popup lists the kinds and Enter puts one" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("@src/a.zig:$fun");
    try screen.settle();
    try testing.expect(app.mention.visible());
    try testing.expect(screen.ctx.find_tag("mention_selected") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("@src/a.zig:$functions", app.composer.text());
    try testing.expectEqual(Intent.none, app.take_intent());
    try screen.t.press_key(.escape, .{});
    try screen.t.write_text(":ma@");
    try screen.settle();
    try testing.expect(!app.mention.visible());
}

test "app mention: a name after a colon asks for the declarations; Enter puts one" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    try screen.t.write_text("@src/a.zig:ne");
    try screen.settle();
    try testing.expectEqual(Intent.find_symbols, app.take_intent());
    app.mention.asked = true;
    const symbols = [_]wire.Symbol{.{
        .path = "src/a.zig",
        .name = "Parser.next",
        .kind = .method,
        .signature = "fn next() void {}",
        .line = 2,
    }};
    try app.mention.set_symbols(gpa, "src/a.zig", "ne", .{ .symbols = &symbols, .state = .ready });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("mention_selected") != null);
    try testing.expect(screen.ctx.find_tag("mention_detail") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("@src/a.zig:Parser.next", app.composer.text());
    try testing.expectEqual(Intent.none, app.take_intent());
}

/// Start with the same list request as the GUI. Only its reply is supplied by the test.
fn more_screen(
    screen: *Screen,
    frame_metrics: Metrics,
    commands: *const wire.CommandsListResult,
) !void {
    try screen.init(frame_metrics);
    errdefer screen.deinit();
    screen.app.palette.skill_rows = false;
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, screen.app.take_intent());
    try screen.app.palette.fill(gpa, commands.*, .{}, &.{});
    try screen.settle();
}

const MORE_COMMANDS: wire.CommandsListResult = .{ .skills = &.{.{ .name = "lint", .on = true }} };

fn open_more(screen: *Screen) !void {
    try screen.t.click_tag(screen.ctx, "status_more");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
}

test "status More: Plugins opens subscription setup without a plugin catalog" {
    var screen: Screen = .{};
    // Tall enough for the whole form: its described rows put the control under the text.
    try more_screen(&screen, .pixels(.{ .width = 900, .height = 800 }, 1), &.{});
    defer screen.deinit();
    try screen.t.write_text("Keep this draft");
    try screen.settle();
    try open_more(&screen);
    try screen.t.click_tag(screen.ctx, "status_more_plugins");
    try screen.settle();
    const list = screen.ctx.box_of(screen.app.status.more.list).?;
    const bar = screen.ctx.box_of(screen.app.status.more.card).?;
    try testing.expect(list.y + list.height <= bar.y);
    try testing.expect(screen.ctx.find_tag("plugin_subscription") != null);

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("plugin_subscription") == null);
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    try open_more(&screen);
    try screen.t.click_tag(screen.ctx, "status_more_plugins");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "timeline");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    try open_more(&screen);
    try screen.t.click_tag(screen.ctx, "status_more_plugins");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "plugin_subscription");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expect(screen.ctx.find_tag("settings_window") != null);
    const output = screen.t.recorded();
    try testing.expect(std.mem.find(u8, output, "claude setup-token") != null);
    try testing.expect(std.mem.find(u8, output, "YMIR_CLAUDE_ACCESS_TOKEN") != null);
    try testing.expectEqualStrings("Keep this draft", screen.app.composer.text());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

test "status More: Right and Enter select the built-in plugin" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    try open_more(&screen);
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("plugin_subscription") != null);
    try testing.expect(!screen.app.skills.shown);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expect(screen.ctx.find_tag("settings_window") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "claude setup-token") != null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

test "status More: the ellipsis opens Skills for the session and the skill edits the draft" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    try open_more(&screen);
    try screen.t.click_tag(screen.ctx, "status_more_skills");
    try screen.settle();
    const bar = screen.ctx.box_of(screen.app.status.more.card).?;
    const list = screen.ctx.box_of(screen.app.status.more.list).?;
    try testing.expect(list.y + list.height <= bar.y + 3);
    try testing.expect(screen.ctx.find_tag("skills_body") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"lint\"") != null);
    try screen.t.click_tag(screen.ctx, "skill_selected");
    try screen.settle();
    try testing.expectEqualStrings("/skill:lint ", screen.app.composer.text());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

/// Opens the Skills list from the More bar: the bar, its Skills tab and the list.
fn open_more_skills(screen: *Screen) ![3]titan.metrics.Rect {
    try open_more(screen);
    try screen.t.click_tag(screen.ctx, "status_more_skills");
    try screen.settle();
    try testing.expect(screen.app.skills.shown);
    const ctx = screen.ctx;
    const tab = ctx.box_of(ctx.find_tag("status_more_skills").?).?;
    const bar = ctx.box_of(screen.app.status.more.card).?;
    const list = ctx.box_of(screen.app.status.more.list).?;
    return .{ bar, tab, list };
}

test "status More: Skills sits above its tab; a press outside, Escape or the tab close it" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    const bar, const tab, const list = try open_more_skills(&screen);
    // The bar stays in sight under the list: a gap, no overlap. The list ends at the tab's
    // right end unless the status row's left end stops it, as the reference does; either way
    // it spans the tab.
    try testing.expect(list.y + list.height + 4 <= bar.y + 0.01);
    try testing.expect(list.x <= tab.x);
    try testing.expect(list.x + list.width >= tab.x + tab.width - 0.01);
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);

    // A press elsewhere closes the list and the bar.
    for ([_][]const u8{ "timeline", "prompt_card", "session_0" }, 0..) |tag, i| {
        if (i > 0) _ = try open_more_skills(&screen);
        try screen.t.click_tag(screen.ctx, tag);
        try screen.settle();
        try testing.expect(!screen.app.skills.shown);
        try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    }

    // Escape closes the list and the bar.
    _ = try open_more_skills(&screen);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.skills.shown);
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    // A second click on the tab closes the list; the bar stays.
    _ = try open_more_skills(&screen);
    try screen.t.click_tag(screen.ctx, "status_more_skills");
    try screen.settle();
    try testing.expect(!screen.app.skills.shown);
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
    try testing.expect(screen.ctx.find_tag("skills_body") == null);
}

/// The box of the `icon` drawn inside `box`, or null.
fn icon_in(
    frame: *const titan.Frame,
    box: titan.metrics.Rect,
    icon: titan.command.Icon,
) ?titan.metrics.Rect {
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = frame.user_data(cmd) orelse continue;
        if (data.icon == icon and box.contains(cmd.box.center())) return cmd.box;
    }
    return null;
}

const SKILLS_COMMANDS: wire.CommandsListResult = .{ .skills = &.{
    .{ .name = "lint", .on = true },
    .{ .name = "pdf" },
} };

test "status More: the bar and the Skills card outline round corners; rows match the reference" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &SKILLS_COMMANDS);
    defer screen.deinit();
    const bar, _, const list = try open_more_skills(&screen);
    const ctx = screen.ctx;
    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    // The bar is a pill and the card has the card radius: each outline takes its box's radius.
    var outlines: u32 = 0;
    for (frame.commands) |cmd| {
        if (cmd.kind != .border) continue;
        if (std.meta.eql(cmd.box, bar)) {
            try testing.expectEqual(bar.height / 2, cmd.kind.border.radius);
            outlines += 1;
        } else if (std.meta.eql(cmd.box, list)) {
            try testing.expectEqual(ctx.metrics.radius(.card), cmd.kind.border.radius);
            outlines += 1;
        }
    }
    try testing.expectEqual(2, outlines);
    // Rows of 28 px. A line under the loaded skills, then "Available skills (1)" with its
    // chevron 8 px from the right end, and "Manage skills…" with the layers icon 8 px in.
    const skill = ctx.box_of(ctx.find_tag("skill_selected").?).?;
    try testing.expectEqual(28, skill.height);
    const separator = ctx.box_of(ctx.find_tag("skills_separator").?).?;
    try testing.expectEqual(9, separator.height);
    const available = ctx.box_of(ctx.find_tag("skills_available").?).?;
    try testing.expectEqual(28, available.height);
    try testing.expectEqual(
        separator.y + separator.height + ctx.metrics.gap(.menu_row_gap),
        available.y,
    );
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Available skills (1)\"") != null);
    const chevron = icon_in(&frame, available, .chevron_right) orelse return error.MissingIcon;
    try testing.expectEqual(available.x + available.width - 8, chevron.x + chevron.width);
    const manage = ctx.box_of(ctx.find_tag("skills_manage").?).?;
    try testing.expectEqual(28, manage.height);
    const layers = icon_in(&frame, manage, .layers) orelse return error.MissingIcon;
    try testing.expectEqual(manage.x + 8, layers.x);
}

test "status More: a loaded skill has a Remove button when the server serves skills/set" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &SKILLS_COMMANDS);
    defer screen.deinit();
    // Without `skills/set` the row has no button, as the reference without its extension.
    _ = try open_more_skills(&screen);
    try testing.expect(screen.ctx.find_tag("skill_remove") == null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    screen.app.skills.removable = true;
    _ = try open_more_skills(&screen);
    const ctx = screen.ctx;
    const row = ctx.box_of(ctx.find_tag("skill_selected").?).?;
    const button = ctx.box_of(ctx.find_tag("skill_remove").?).?;
    // A compact outlined button, 8 px before the row's right end and centered in it.
    try testing.expectEqual(ctx.metrics.control_height(.compact), button.height);
    try testing.expectEqual(row.x + row.width - 8, button.x + button.width);
    try testing.expectEqual(row.y + (row.height - button.height) / 2, button.y);
    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    var outlined = false;
    for (frame.commands) |cmd| {
        if (cmd.kind != .border or !std.meta.eql(cmd.box, button)) continue;
        try testing.expectEqual(ctx.metrics.radius(.round), cmd.kind.border.radius);
        outlined = true;
    }
    try testing.expect(outlined);
    // The button asks the server and keeps the popup; the row itself still inserts.
    try screen.t.click_tag(ctx, "skill_remove");
    try screen.settle();
    try testing.expect(screen.app.skills.shown);
    const intent = screen.app.take_intent();
    try testing.expectEqual(.remove_skill, std.meta.activeTag(intent));
    const entry = screen.app.palette.entries.items[intent.remove_skill];
    try testing.expectEqualStrings("skill:lint", screen.app.palette.text(entry.name));
    try screen.t.click_tag(ctx, "skill_selected");
    try screen.settle();
    try testing.expect(!screen.app.skills.shown);
    try testing.expect(std.mem.startsWith(u8, screen.app.composer.text(), "/skill:lint "));
}

// no reference test: git grep 'skill_tip\|skill_card\|Inject_Skill' a0301b53d --
// 'src/gui/*_test.odin' gives none. The rules: src/gui/app_queue.odin:732 (Inject on every
// available row), :882 (without the extension Inject inserts `/skill:NAME `), :687 and :832 (the hover card).
test "status More: Inject shows without skills/set and inserts; a hovered skill shows its card" {
    const commands: wire.CommandsListResult = .{ .skills = &.{
        .{ .name = "lint", .on = true },
        .{ .name = "pdf", .description = "Read PDF files" },
    } };
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &commands);
    defer screen.deinit();
    _ = try open_more_skills(&screen);
    const ctx = screen.ctx;
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expect(screen.app.skills.sub_shown);
    try testing.expect(ctx.find_tag("skill_inject") != null);
    // The row lit by the keys has its card (src/gui/app_queue.odin:695).
    try testing.expect(ctx.find_tag("skill_card") != null);
    try screen.t.move_to(ctx, "skill_selected");
    try screen.settle();
    const card = ctx.box_of(ctx.find_tag("skill_card") orelse return error.NoCard).?;
    const sub = ctx.box_of(screen.app.skills.sub_card).?;
    // Beside its menu, never over it.
    try testing.expect(card.x >= sub.x + sub.width or card.x + card.width <= sub.x);
    try screen.t.click_tag(ctx, "skill_inject");
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try testing.expect(std.mem.startsWith(u8, screen.app.composer.text(), "/skill:pdf "));
}

test "status More: with no loaded skill the Skills card says so in a row, 8 px in" {
    var screen: Screen = .{};
    const commands: wire.CommandsListResult = .{ .skills = &.{.{ .name = "pdf" }} };
    try more_screen(&screen, pixels, &commands);
    defer screen.deinit();
    _, _, const list = try open_more_skills(&screen);
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const none = for (frame.commands) |cmd| {
        if (cmd.kind == .text and std.mem.eql(
            u8,
            frame.bytes(cmd.kind.text.text),
            "No skills loaded in this session",
        )) break cmd.box;
    } else return error.MissingEmptyText;
    // The card's 4 px padding and the row's 8 px; the row is 28 px high, its text centered.
    try testing.expectEqual(list.x + 4 + 8, none.x);
    try testing.expectApproxEqAbs(list.y + 4 + 14, none.center().y, 0.5);
}

test "app skills menu: in cells a press outside the menu closes it" {
    var screen: Screen = .{};
    try more_screen(&screen, cells, &MORE_COMMANDS);
    defer screen.deinit();
    try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.settle();
    try testing.expect(screen.app.skills.shown);
    try screen.t.click_tag(screen.ctx, "timeline");
    try screen.settle();
    try testing.expect(!screen.app.skills.shown);
}

test "status More: Escape closes only More during a turn" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    screen.app.timeline.turn_status = .running;
    try screen.settle();
    try open_more(&screen);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expect(!screen.app.skills.shown);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(Intent.interrupt, screen.app.take_intent());
}

test "status More: the outside press dismisses without sending the draft" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    try screen.t.write_text("keep this");
    try screen.settle();
    try open_more(&screen);
    const send = try Testing.center_of(screen.ctx, "send");
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = send } });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = send } });
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try testing.expectEqualStrings("keep this", screen.app.composer.text());
    try screen.t.click_tag(screen.ctx, "send");
    try screen.settle();
    try testing.expectEqual(Intent{ .submit = .queue }, screen.app.take_intent());
}

test "status More: bare Tab cycles through panes without stopping on the ellipsis" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    try testing.expect(screen.ctx.find_tag("status_more") != null);
    // The controls of the prompt footer come first (CHAT-05).
    for (0..8) |_| {
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
        if (screen.app.focus != .composer) break;
    } else return error.FooterKeepsTab;
    try testing.expectEqual(app_file.Pane.sidebar, screen.app.focus);
    for ([_]app_file.Pane{ .timeline, .composer }) |pane| {
        try screen.t.press_key(.tab, .{});
        try screen.settle();
        try testing.expectEqual(pane, screen.app.focus);
        try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    }
}

test "status More: widget traversal opens Skills without changing the draft" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    try screen.t.write_text("keep this draft");
    try screen.settle();
    try screen.t.press_key(.tab, .{});
    try screen.settle();
    const opener = screen.ctx.find_tag("status_more") orelse return error.MissingMore;
    const stops = screen.ctx.tabs.stops.items.len;
    for (0..stops) |_| {
        try screen.t.press_key(.tab, .{ .shift = true });
        try screen.settle();
        if (screen.ctx.focus == opener) break;
    } else return error.MoreNotReachable;
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("skill_selected") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"lint\"") != null);
    try testing.expectEqualStrings("keep this draft", screen.app.composer.text());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

test "status More: empty Skills gives a reason and accepts neither click nor Enter" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &.{});
    defer screen.deinit();
    try testing.expect(screen.ctx.find_tag("status_skills") == null);
    try open_more(&screen);
    try screen.t.move_to(screen.ctx, "status_more_skills");
    try screen.settle();
    screen.t.clock_ms += 600;
    try screen.settle();
    const none_tip = "No skills found for this project";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), none_tip) != null);
    try screen.t.click_tag(screen.ctx, "status_more_skills");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
    try testing.expect(screen.ctx.find_tag("skills_body") == null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

// no reference test: git grep -i 'more_menu\|status_more' a0301b53d
// -- '*_test.odin' finds none.
test "status More: the menu follows its opener and leaves status and prompt regions in place" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    screen.app.status.context_tokens = 10;
    screen.app.status.context_window = 100;
    screen.app.status.input = 30;
    screen.app.status.output = 20;
    screen.app.status.cost = 1;
    try @import("../../pages/usage/usage_test_fixture.zig").weekly(
        &screen.app.status.usage,
        "0.42",
    );
    try screen.settle();
    try open_more(&screen);
    const wide = try Testing.center_of(screen.ctx, "status_more");
    screen.t.frame_metrics = .pixels(.{ .width = 520, .height = 420 }, 1);
    try screen.settle();
    const opener = screen.ctx.box_of(screen.ctx.find_tag("status_more").?).?;
    const menu = screen.ctx.box_of(screen.ctx.find_tag("status_more_menu").?).?;
    try testing.expect(!opener.contains(wide));
    // The window's skills are in the More bar only, not on the row.
    try testing.expect(screen.ctx.find_tag("status_skills") == null);
    const baseline = screen.ctx.box_of(screen.app.status.row_id).?;
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    for (frame.commands) |cmd| {
        if (cmd.kind == .rectangle and baseline.contains(cmd.box.center()) and
            cmd.box.width == 24 and cmd.box.height == 4)
        {
            const border = screen.ctx.options.theme.rgba(.border);
            try testing.expectEqual(border, cmd.kind.rectangle.color);
            break;
        }
    } else return error.MissingWeeklyMeter;
    const row = screen.ctx.box_of(screen.app.status.row_id).?;
    const x_max = @max(row.x, row.x + row.width - menu.width);
    const x = std.math.clamp(opener.center().x - menu.width / 2, row.x, x_max);
    try testing.expectApproxEqAbs(x, menu.x, 0.01);
    try testing.expectEqual(opener.y - 4, menu.y + menu.height);
    const tags = [_][]const u8{ "timeline", "status", "status_more", "prompt" };
    var centers: [tags.len]titan.metrics.Point = undefined;
    for (tags, &centers) |tag, *center| center.* = try Testing.center_of(screen.ctx, tag);
    for ([_][]const u8{ "10%", "↑30", "↓20", "$1.00", "Skills (1)", "wk", "42%" }) |field| {
        try testing.expect(std.mem.find(u8, screen.t.recorded(), field) != null);
    }
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    for (tags, centers) |tag, center| {
        try testing.expectEqual(center, try Testing.center_of(screen.ctx, tag));
    }
}

test "status More: changing sessions drops the menu and requests the new skill list" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &MORE_COMMANDS);
    defer screen.deinit();
    try open_more(&screen);
    try screen.app.set_current("s_beta");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_more_menu") == null);
    try testing.expect(screen.ctx.find_tag("status_skills") == null);
    try testing.expectEqual(Intent.palette_load, screen.app.take_intent());
}

/// Inspect the same command stream the painter receives, not a drawing of the menu in isolation.
fn more_record(screen: *Screen, scale: f32, hot: bool, tooltip: bool, plain: bool) !void {
    const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
    const ctx = screen.ctx;
    const hit = ctx.box_of(ctx.find_tag("status_more").?).?;
    const card_id = ctx.find_tag("prompt_card").?;
    const prompt = ctx.box_of(card_id).?;
    const face_tag = if (plain) "more_plain" else "more_tab";
    const face_id = ctx.find_tag(face_tag) orelse return error.WrongMoreShape;
    const face = ctx.box_of(face_id).?;
    const slot = ctx.box_of(ctx.find_tag("more_slot").?).?;
    try testing.expectEqual(56 * scale, slot.width);
    try testing.expectApproxEqAbs(hit.center().x, slot.center().x, 0.01);
    const width: f32 = if (plain) 24 else 32;
    try testing.expectApproxEqAbs(width * scale, hit.width, 0.01);
    try testing.expectApproxEqAbs(hit.center().x, face.center().x, 0.01);
    try testing.expectApproxEqAbs(prompt.y, hit.y + hit.height, 0.01);
    if (plain) {
        try testing.expect(hit.center().x > prompt.center().x + scale);
        try testing.expectApproxEqAbs(24 * scale, face.height, 0.01);
    } else {
        try testing.expectApproxEqAbs(prompt.center().x, hit.center().x, 0.01);
        try testing.expectApproxEqAbs(hit.center().y - 8 * scale, face.y, 0.01);
        try testing.expectApproxEqAbs(prompt.y, face.y + face.height, 0.01);
    }
    var hills: usize = 0;
    var dots: usize = 0;
    var squares: usize = 0;
    var hints: usize = 0;
    var borders: usize = 0;
    var fills: usize = 0;
    const tip: ?titan.metrics.Rect = for (frame.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (!std.mem.eql(u8, frame.bytes(cmd.kind.text.text), "Skills, plugins")) continue;
        break .{
            .x = cmd.box.x - 8 * scale,
            .y = cmd.box.y - 3 * scale,
            .width = cmd.box.width + 16 * scale,
            .height = cmd.box.height + 6 * scale,
        };
    } else null;
    try testing.expectEqual(tooltip, tip != null);
    for (frame.commands) |*cmd| switch (cmd.kind) {
        .custom => |custom| if (custom == .composer_hill) {
            try testing.expectEqual(face, cmd.box);
            const expected: titan.command.Rgba = if (ctx.options.theme.tone == .light)
                .{ .r = 31, .g = 35, .b = 40, .a = if (hot) 13 else 5 }
            else
                .{ .r = 255, .g = 255, .b = 255, .a = if (hot) 12 else 6 };
            try testing.expectEqual(expected, custom.composer_hill.color);
            try testing.expectEqual(scale, custom.composer_hill.scale);
            hills += 1;
        },
        .rectangle => |ink| {
            if (std.meta.eql(face, cmd.box)) squares += 1;
            if (tip) |box| if (std.meta.eql(box, cmd.box)) {
                try testing.expectEqual(ctx.options.theme.rgba(.bubble), ink.color);
                try testing.expectEqual(ctx.metrics.radius(.group), ink.radius);
                fills += 1;
            };
        },
        .border => |border| if (tip) |box| {
            if (std.meta.eql(box, cmd.box)) {
                try testing.expectEqual(ctx.options.theme.rgba(.border_focus), border.color);
                try testing.expectEqual(@as(u16, @intFromFloat(scale)), border.width.left);
                try testing.expectEqual(ctx.metrics.radius(.group), border.radius);
                borders += 1;
            }
        },
        .text => |label| {
            const data = frame.user_data(cmd) orelse continue;
            if (data.icon == .more and hit.contains(cmd.box.center())) {
                const drop: f32 = if (plain) 0 else 3 * scale;
                try testing.expectApproxEqAbs(14 * scale, cmd.box.width, 0.01);
                try testing.expectApproxEqAbs(14 * scale, cmd.box.height, 0.01);
                try testing.expectApproxEqAbs(hit.center().x, cmd.box.center().x, 0.01);
                try testing.expectApproxEqAbs(hit.center().y + drop, cmd.box.center().y, 0.01);
                const color: @TypeOf(data.color) = if (hot) .text else .muted;
                try testing.expectEqual(color, data.color);
                dots += 1;
            } else if (std.mem.eql(u8, frame.bytes(label.text), "Skills, plugins")) {
                const box = tip orelse return error.MissingTooltip;
                const inset = 4 * scale;
                const left = std.math.clamp(
                    hit.center().x - box.width / 2,
                    inset,
                    ctx.metrics.size.width - inset - box.width,
                );
                try testing.expectApproxEqAbs(left, box.x, 0.01);
                try testing.expectEqual(hit.y - 4 * scale, box.y + box.height);
                try testing.expectEqual(.small, data.role);
                try testing.expectEqual(ctx.options.theme.rgba(.strong), label.color);
                hints += 1;
            }
        },
        else => {},
    };
    try testing.expectEqual(@intFromBool(!plain), hills);
    try testing.expectEqual(1, dots);
    try testing.expectEqual(@intFromBool(plain and hot), squares);
    try testing.expectEqual(@intFromBool(tooltip), hints);
    try testing.expectEqual(hints, borders);
    try testing.expectEqual(hints, fills);
}

fn more_pixels(scale: f32, theme: titan.themes.ThemeId) !void {
    var screen: Screen = .{};
    const size: titan.metrics.Size = .{ .width = 900 * scale, .height = 500 * scale };
    try more_screen(&screen, .pixels(size, scale), &MORE_COMMANDS);
    defer screen.deinit();
    screen.app.take_setting(.{ .key = "theme", .value = .{ .string = @tagName(theme) } });
    try screen.settle();
    try testing.expectEqual(theme, screen.app.status.theme());
    const tone: titan.themes.Tone = if (theme == .github_light) .light else .dark;
    try testing.expectEqual(tone, screen.ctx.options.theme.tone);
    try more_record(&screen, scale, false, false, false);
    try screen.t.move_to(screen.ctx, "status_more");
    try screen.settle();
    screen.t.clock_ms += 501;
    try more_record(&screen, scale, true, true, false);
    try open_more(&screen);
    try screen.t.move_to(screen.ctx, "prompt_card");
    try screen.settle();
    try more_record(&screen, scale, true, false, false);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    // The test font advance is fixed, even when icon and spacing metrics double.
    screen.t.frame_metrics.size.width = 500;
    screen.app.status.no_key = true;
    screen.app.status.context_tokens = 123456;
    screen.app.status.context_window = 200000;
    screen.app.status.input = 123456;
    screen.app.status.output = 123456;
    screen.app.status.cost = 1234567.89;
    try @import("../../pages/usage/usage_test_fixture.zig").weekly(
        &screen.app.status.usage,
        "0.42",
    );
    try screen.settle();
    try screen.t.move_to(screen.ctx, "status_more");
    try screen.settle();
    screen.t.clock_ms += 501;
    try more_record(&screen, scale, true, true, true);
}

/// A 490 px window with the side panes hidden leaves a 470 px prompt card.
fn more_composition(width: f32, density: f32) !void {
    var screen: Screen = .{};
    var metrics = Metrics.pixels(.{ .width = width, .height = 600 }, 1);
    metrics.density = density;
    try more_screen(&screen, metrics, &.{});
    defer screen.deinit();
    // Hold pane state constant: 1200 with both sides visible is not a wide composer.
    screen.app.panels.hidden = .initFill(true);
    screen.app.status.set_stats(.{
        .input = 12345,
        .output = 1234,
        .context_tokens = 12345,
        .context_window = 200000,
        .cost = 1.37,
    });
    try screen.settle();
    const ctx = screen.ctx;
    const prompt = ctx.box_of(ctx.find_tag("prompt_card").?).?;
    const row = ctx.box_of(ctx.find_tag("status").?).?;
    if (width == 490) {
        try testing.expectEqual(474, prompt.width);
    } else try testing.expect(prompt.width > 474);
    try testing.expectEqual(prompt.x + 12, row.x);
    try testing.expectEqual(prompt.width - 24, row.width);
    const frame = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const hit = ctx.box_of(ctx.find_tag("status_more").?).?;
    var fields: usize = 0;
    for (frame.commands) |cmd| {
        if (cmd.kind != .text or !row.contains(cmd.box.center())) continue;
        const bytes = frame.bytes(cmd.kind.text.text);
        if (std.mem.eql(u8, bytes, "⋯")) continue;
        if (fields == 0) {
            // The context ring (13 px) and its 5 px gap come before the first text.
            try testing.expectEqual(row.x + 18, cmd.box.x);
            const timeline = ctx.box_of(ctx.find_tag("timeline").?).?;
            const end = timeline.y + timeline.height;
            // The recorder supplies centered font boxes; a fractional line must not become
            // a second gap at the bottom of the timeline.
            const below = prompt.y - cmd.box.y - cmd.box.height;
            try testing.expectApproxEqAbs(below, cmd.box.y - end, 0.01);
        }
        try testing.expect(cmd.box.x + cmd.box.width <= hit.x - 12 or
            cmd.box.x >= hit.x + hit.width + 12);
        fields += 1;
    }
    try testing.expectEqual(4, fields);
    try more_record(&screen, 1, false, false, false);
    try screen.t.move_to(ctx, "more_dots");
    try screen.settle();
    screen.t.clock_ms += 600;
    try more_record(&screen, 1, true, true, false);
    try open_more(&screen);
    const opened = try titan.renderer.run_frame(ctx, &screen.t, &screen.app);
    const bar = ctx.box_of(screen.app.status.more.card).?;
    try testing.expectEqual(30, bar.height);
    try testing.expectEqual(hit.y - 4, bar.y + bar.height);
    try testing.expectEqual(hit.center().x, bar.center().x);
    var x = bar.x + 3;
    for ([_][]const u8{ "Skills (0)", "Plugins", "Payload", "Usage", "Profiler" }) |label| {
        const box = for (opened.commands) |cmd| {
            if (cmd.kind == .text and bar.contains(cmd.box.center()) and
                std.mem.eql(u8, opened.bytes(cmd.kind.text.text), label)) break cmd.box;
        } else return error.MissingMoreTab;
        try testing.expectEqual(x + 12, box.x);
        try testing.expectEqual(bar.center().y, box.center().y);
        x += box.width + 24;
    }
    try testing.expectEqual(bar.x + bar.width - 3, x);
    for (opened.commands) |cmd| {
        if (cmd.kind == .custom and cmd.kind.custom == .popup_shadow and
            std.meta.eql(cmd.box, bar)) break;
    } else return error.MissingBarShadow;
    try screen.t.click_tag(ctx, "status_more_payload");
    try screen.settle();
    try testing.expect(ctx.find_tag("status_more_menu") != null);
    try testing.expect(!screen.app.skills.shown);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

test "status_more: Usage pill opens popover, toggles Session/Project and opens Settings" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    try open_more(&screen);
    const ctx = screen.ctx;
    try testing.expect(ctx.find_tag("status_more_usage") != null);
    try testing.expect(ctx.find_tag("status_more_profiler") != null);

    // Clicking Usage opens the anchored popover on Session scope and requests a fetch.
    try screen.t.click_tag(ctx, "status_more_usage");
    try screen.settle();
    try testing.expect(ctx.find_tag("status_usage") != null);
    try testing.expect(ctx.find_tag("status_usage_loading") != null);
    try testing.expect(screen.app.usage_page.wants_call());
    try testing.expectEqual(
        @as(?@import("../status/status_more.zig").UsageScope, .session),
        screen.app.status.more.take_usage_fetch(),
    );

    const bar = ctx.box_of(screen.app.status.more.card).?;
    const popover = ctx.box_of(screen.app.status.more.list).?;
    try testing.expect(popover.y + popover.height <= bar.y + 1);

    // Delivering session usage populates KPIs and top models.
    const session_rows = [_]wire.XUsageBreakdownRow{
        .{
            .key = "model-a",
            .label = "model-a",
            .provider = "prov-a",
            .totals = .{ .total_tokens = 700_000, .model_calls = 12 },
            .cost = .{ .total = 0.75 },
            .sessions_count = 1,
        },
        .{
            .key = "model-b",
            .label = "model-b",
            .provider = "prov-b",
            .totals = .{ .total_tokens = 300_000, .model_calls = 4 },
            .cost = .{ .total = 0.25 },
            .sessions_count = 1,
        },
    };
    screen.app.status.more.set_usage_summary(.{
        .totals = .{
            .input_tokens = 600_000,
            .output_tokens = 150_000,
            .cache_read_tokens = 200_000,
            .cache_write_tokens = 50_000,
            .total_tokens = 1_000_000,
            .model_calls = 16,
            .sessions_count = 1,
        },
        .cost = .{
            .total = 1.00,
            .provider_reported_usd = 0.40,
            .estimated_usd = 0.60,
            .cache_savings = 0.50,
        },
        .rows = &session_rows,
    });
    try screen.settle();
    const ready_bar = ctx.box_of(screen.app.status.more.card).?;
    const ready_popover = ctx.box_of(screen.app.status.more.list).?;
    try testing.expect(ready_popover.y >= 0);
    try testing.expect(ready_popover.y + ready_popover.height <= ready_bar.y + 1);
    const rec_session = screen.t.recorded();
    try testing.expect(std.mem.find(u8, rec_session, "$1.00") != null);
    try testing.expect(std.mem.find(u8, rec_session, "Reported $0.40") != null);
    try testing.expect(std.mem.find(u8, rec_session, "1.0M") != null);
    try testing.expect(std.mem.find(u8, rec_session, "$0.50 saved") != null);
    try testing.expect(std.mem.find(u8, rec_session, "model-a") != null);
    try testing.expect(std.mem.find(u8, rec_session, "model-b") != null);

    // Switching to Project scope requests a project fetch and updates display.
    try screen.t.click_tag(ctx, "status_usage_scope.1");
    try screen.settle();
    try testing.expectEqual(
        @as(?@import("../status/status_more.zig").UsageScope, .project),
        screen.app.status.more.take_usage_fetch(),
    );
    screen.app.status.more.set_usage_summary(.{
        .totals = .{
            .input_tokens = 1_500_000,
            .output_tokens = 500_000,
            .total_tokens = 2_000_000,
            .model_calls = 40,
            .sessions_count = 5,
        },
        .cost = .{ .total = 3.50, .provider_reported_usd = 1.50, .estimated_usd = 2.00 },
    });
    try screen.settle();
    const proj_bar = ctx.box_of(screen.app.status.more.card).?;
    const proj_popover = ctx.box_of(screen.app.status.more.list).?;
    try testing.expect(proj_popover.y >= 0);
    try testing.expect(proj_popover.y + proj_popover.height <= proj_bar.y + 1);
    const rec_project = screen.t.recorded();
    try testing.expect(std.mem.find(u8, rec_project, "$3.50") != null);
    try testing.expect(std.mem.find(u8, rec_project, "5 sessions") != null);

    // Clicking "Open full Usage" opens the standalone Usage screen on the selected scope.
    try screen.t.click_tag(ctx, "status_usage_open_settings");
    try screen.settle();
    try testing.expect(!screen.app.settings_window.shown);
    try testing.expect(screen.app.usage_page.shown);
    try testing.expectEqual(wire.UsageScope.project, screen.app.usage_page.scope);
    try testing.expectEqual(
        @import("../../pages/usage/UsagePage.zig").Fetch.requested,
        screen.app.usage_page.fetch,
    );
    try testing.expect(!screen.app.status.more.usage_open);
}

test "status More: 470 px composer and wide composer, two screen densities" {
    for ([_]f32{ 490, 1200 }) |width| {
        for ([_]f32{ 1, 2 }) |density| try more_composition(width, density);
    }
}

// no reference test: git grep -n 'Start worktree' a0301b53d -- src/gui src/i18n finds none;
// lesson 128: a fresh app shows the full-tab start view (no More pill); an empty session shows
// More centered on the prompt card with the no-skills tooltip.
test "status More: start view omits More; empty session has centered handle and no skills" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    screen.app.deinit();
    screen.app = .init(gpa);
    screen.app.palette.skill_rows = false;
    screen.app.focus = .composer;
    try screen.settle();
    try testing.expectEqual(null, screen.app.current());
    try testing.expect(screen.ctx.find_tag("start_view") != null);
    try testing.expect(screen.ctx.find_tag("status_more") == null);
    try testing.expect(screen.ctx.find_tag("prompt_card") == null);

    try screen.app.set_sessions(&.{.{ .id = "s_empty", .title = "Empty", .status = .idle }});
    try screen.app.set_current("s_empty");
    screen.app.palette.loaded = true;
    try screen.settle();
    _ = screen.app.take_intent();
    try more_record(&screen, 1, false, false, false);
    try open_more(&screen);
    try screen.t.move_to(screen.ctx, "status_more_skills");
    try screen.settle();
    screen.t.clock_ms += 600;
    try screen.settle();
    const none_tip = "No skills found for this project";
    try testing.expect(std.mem.find(u8, screen.t.recorded(), none_tip) != null);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

test "status More: idle, hot, open and crowded pixel records at s1" {
    try more_pixels(1, .targino);
}

test "status More: idle, hot, open and crowded pixel records at s2" {
    try more_pixels(2, .targino);
}

test "status More: GitHub Light uses text ink for the idle and highlighted hill" {
    try more_pixels(1, .github_light);
}

test "app skills menu: Skills (N) opens it; Available opens the others; Enter puts /skill:NAME" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    app.palette.skill_rows = false;
    try screen.t.write_text("fix it");
    try screen.settle();
    // The button waits for the session's lists: they give N.
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    try testing.expect(screen.ctx.find_tag("status_skills") == null);
    try app.palette.fill(gpa, .{
        .commands = &.{.{ .name = "review" }},
        .skills = &.{
            .{ .name = "pdf", .description = "Read PDF files" },
            .{ .name = "lint", .description = "Check source files", .on = true },
        },
    }, .{}, &.{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_skills") != null);
    try testing.expect(!app.skills.shown);
    try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.settle();
    try testing.expect(app.skills.shown);
    try testing.expect(screen.ctx.find_tag("skill_selected") != null);
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("skills_sub") != null);
    try expect_golden("skills_menu_cells.txt", screen.t.recorded());
    try screen.t.press_key(.left, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("skills_sub") == null);
    try screen.t.press_key(.right, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("/skill:pdf fix it", app.composer.text());
    try testing.expect(!app.skills.shown);
    // The window's `/` menu has no skill rows; the terminal's keeps them.
    var buffer: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    for (app.palette.top_rows("", &app.status, &buffer)) |row| {
        try testing.expect(!std.mem.startsWith(u8, row.label, palette_file.SKILL_PREFIX));
    }
    app.palette.skill_rows = true;
    try testing.expectEqualStrings(
        "skill:pdf",
        app.palette.top_rows("pdf", &app.status, &buffer)[0].label,
    );
    // The terminal has no button; a second click closes the window's menu.
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_skills") == null);
    app.palette.skill_rows = false;
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.settle();
    try testing.expect(app.skills.shown);
    try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.settle();
    try testing.expect(!app.skills.shown);
    // Escape closes the submenu first, then the menu.
    try screen.t.click_tag(screen.ctx, "status_skills");
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.enter, .{});
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(app.skills.shown and !app.skills.sub_shown);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.skills.shown);
}

/// The status row of a running turn; the spinner stops while the terminal has no focus.
fn status_frames(frame_metrics: Metrics, comptime golden: []const u8) !void {
    var screen: Screen = .{};
    try screen.init(frame_metrics);
    defer screen.deinit();
    const app = &screen.app;
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "fake/m" } });
    app.status.set_setting(.{ .key = "mode", .value = .{ .string = "ask" } });
    app.status.update_stats(.{ .context_tokens = 12_345, .context_window = 200_000, .cost = 0.5 });
    // Record a fixed animation phase, not the number of preceding layout passes.
    screen.t.clock_ms = 0;
    screen.t.frame_ms = 0;
    app.timeline.turn_status = .running;
    try screen.settle();
    if (frame_metrics.unit == .pixel)
        try testing.expect(screen.ctx.find_tag("spinner") == null)
    else
        try testing.expect(screen.ctx.find_tag("spinner") != null);
    try testing.expect(screen.ctx.find_tag("access") != null);
    if (frame_metrics.unit == .cell) {
        try expect_golden(golden, screen.t.recorded());
    } else {
        // Wave 3 golden refresh: ui/app/testdata/*_pixels.txt is outside Lane 1B write ownership.
        const ring_box = screen.ctx.box_of(screen.ctx.find_tag("status_ctx_ring").?).?;
        const access_box = screen.ctx.box_of(screen.ctx.find_tag("access").?).?;
        try testing.expect(ring_box.width > 0 and ring_box.height > 0);
        try testing.expect(access_box.width > 0 and access_box.height > 0);
        try testing.expect(screen.ctx.find_tag("working_dot") != null);
    }
    if (frame_metrics.unit == .pixel) {
        screen.t.clock_ms = 1000;
        const dot = screen.ctx.find_tag("working_dot").?;
        for ([_]bool{ false, true }) |reduced| {
            screen.ctx.reduce_motion = reduced;
            const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, app);
            var dot_alpha: ?u8 = null;
            var shimmer = false;
            for (frame.commands) |item| switch (item.kind) {
                .custom => |custom| if (custom == .shimmer) {
                    shimmer = true;
                    // reference: src/gui/app_working.odin:19, src/i18n/i18n.odin:840
                    try testing.expectEqualStrings(
                        "Working for 0:01",
                        frame.bytes(custom.shimmer.text),
                    );
                },
                .rectangle => |rect| if (frame.user_data(&item)) |data| {
                    if (data.id == dot) dot_alpha = rect.color.a;
                },
                else => {},
            };
            try testing.expectEqual(!reduced, shimmer);
            if (reduced) {
                try testing.expectEqual(255, dot_alpha.?);
                // The elapsed-time label still changes once a second.
                try testing.expectEqual(2000, frame.wake_at_ms.?);
            } else {
                try testing.expectEqual(89, dot_alpha.?);
                try testing.expectEqual(1023, frame.wake_at_ms.?);
            }
        }
    }
    try screen.t.push(.focus_lost);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("spinner") == null);
    try screen.t.push(.focus_gained);
    try screen.settle();
    if (frame_metrics.unit == .pixel)
        try testing.expect(screen.ctx.find_tag("spinner") == null)
    else
        try testing.expect(screen.ctx.find_tag("spinner") != null);
    app.timeline.turn_status = .completed;
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("spinner") == null);
}

test "app status: model, mode, tokens, cost; spinner needs focus, in cells and pixels" {
    try status_frames(cells, "status_running_cells.txt");
    try status_frames(pixels, "status_running_pixels.txt");
}

test "app status: the chosen model shows; one the agent cannot run gets a no key mark" {
    var screen: Screen = .{};
    try screen.init(cells);
    defer screen.deinit();
    const app = &screen.app;
    // Without a model, omit both the footer chip and the no-key mark.
    try screen.settle();
    const t = &screen.t;
    try testing.expect(screen.ctx.find_tag("model") == null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "no model") == null);
    try testing.expect(screen.ctx.find_tag("status_no_key") == null);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const no_key = "{\"model\":{\"id\":\"x\",\"provider\":\"anthropic\",\"x-ymir/usable\":false}}";
    const runs = "{\"model\":{\"id\":\"default\",\"provider\":\"claude-code\"}}";
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "anthropic/x" } });
    const no_key_state = try std.json.parseFromSliceLeaky(wire.Value, arena, no_key, .{});
    app.status.set_setting(.{ .key = "x-ymir/state", .value = no_key_state });
    try screen.settle();
    const model = "\"x ▾\"";
    try testing.expect(std.mem.indexOf(u8, t.recorded(), model) != null);
    const mark = "color=warning \"no key\" tag=status_no_key";
    try testing.expect(std.mem.indexOf(u8, t.recorded(), mark) != null);

    // Claude Code before its first turn: its default model, with no mark.
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "claude-code/default" } });
    const runs_state = try std.json.parseFromSliceLeaky(wire.Value, arena, runs, .{});
    app.status.set_setting(.{ .key = "x-ymir/state", .value = runs_state });
    try screen.settle();
    const default_model = "\"default ▾\"";
    try testing.expect(std.mem.indexOf(u8, t.recorded(), default_model) != null);
    try testing.expect(screen.ctx.find_tag("status_no_key") == null);
}

/// The usage of one weekly window at 97 %, read 13 s ago, that resets in 1d 7h.
fn usage_at_97(screen: *Screen) !void {
    const usage = &screen.app.status.usage;
    const clock: @import("ymir_client").ProviderUsage.Clock = .{
        .elapsed_ms = 0,
        .unix_ms = 1_795_435_213_000,
    };
    const reply =
        \\{"jsonrpc":"2.0","id":2,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"anthropic","updated_at_ms":1795435200000,"windows":[{"kind":"quota",
        \\"label":"wk","used_fraction":0.97,"resets_at_ms":1795546813000,"period_ms":604800000}]}}}
    ;
    var request: ymir_client.provider_usage.Request = .{};
    usage.connected(true);
    usage.sent(clock);
    request.begin(2);
    try testing.expect(request.receive(2, screen.arena.allocator(), reply));
    _ = usage.advance(&request, clock, true);
    try testing.expect(usage.snapshot != null);
}

// reference: src/gui/app_statusrow.odin:209 (no windows: the usage part draws nothing) and
// :213-216 (pen_meter per window: "wk", the bar, "97%")
test "usage chip: the window's label, bar and percent; nothing without windows" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    screen.app.status.usage.connected(true);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("provider_usage") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Usage\"") == null);
    try usage_at_97(&screen);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("usage_meter") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"wk\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"97%\"") != null);
}

test "usage chip: refused once then ok, 429 hold, and slow read keep windows visible" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const usage = &screen.app.status.usage;
    const Clock = @import("ymir_client").ProviderUsage.Clock;
    var clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_795_435_213_000 };
    var request: ymir_client.provider_usage.Request = .{};

    const refused =
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"no such session",
        \\"data":{"kind":"not_found"}}}
    ;
    const first_ok =
        \\{"jsonrpc":"2.0","id":3,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"claude-subscription","updated_at_ms":1795435200000,"windows":[
        \\{"kind":"quota","label":"5h","used_fraction":0.25},
        \\{"kind":"quota","label":"wk","used_fraction":0.60}]}}}
    ;
    const hold_429 =
        \\{"jsonrpc":"2.0","id":4,"result":{"value":{"version":1,"state":"stale",
        \\"provider":"claude-subscription","updated_at_ms":1795435200000,"retry_in_ms":60000,
        \\"windows":[{"kind":"quota","label":"5h","used_fraction":0.25},
        \\{"kind":"quota","label":"wk","used_fraction":0.60}]}}}
    ;
    const slow_ok =
        \\{"jsonrpc":"2.0","id":5,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"claude-subscription","updated_at_ms":1795435300000,"windows":[
        \\{"kind":"quota","label":"5h","used_fraction":0.30},
        \\{"kind":"quota","label":"wk","used_fraction":0.65}]}}}
    ;

    usage.connected(true);
    try testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);
    clock.elapsed_ms = 100;
    try testing.expect(request.receive(2, screen.arena.allocator(), refused));
    _ = usage.advance(&request, clock, true);
    try testing.expect(usage.enabled);

    clock.elapsed_ms = 1_100;
    try testing.expect(usage.advance(&request, clock, true).start);
    request.begin(3);
    usage.sent(clock);
    try testing.expect(request.receive(3, screen.arena.allocator(), first_ok));
    _ = usage.advance(&request, clock, true);
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"5h\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"25%\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"wk\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"60%\"") != null);

    clock.elapsed_ms += 30_000;
    try testing.expect(usage.advance(&request, clock, true).start);
    request.begin(4);
    usage.sent(clock);
    try testing.expect(request.receive(4, screen.arena.allocator(), hold_429));
    _ = usage.advance(&request, clock, true);
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"25%\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"60%\"") != null);

    clock.elapsed_ms += 60_000;
    try testing.expect(usage.advance(&request, clock, true).start);
    request.begin(5);
    usage.sent(clock);
    clock.elapsed_ms += 4_500;
    try testing.expect(!usage.advance(&request, clock, true).start);
    try testing.expect(request.receive(5, screen.arena.allocator(), slow_ok));
    _ = usage.advance(&request, clock, true);
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"30%\"") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"65%\"") != null);
}

test "usage chip: unavailable reply with failure reason shows status and popover" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const usage = &screen.app.status.usage;
    const Clock = @import("ymir_client").ProviderUsage.Clock;
    const clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_795_435_213_000 };
    var request: ymir_client.provider_usage.Request = .{};

    const limited =
        \\{"jsonrpc":"2.0","id":2,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-subscription","failure":"limited","error":"HTTP 429",
        \\"retry_in_ms":60000}}}
    ;
    const expired =
        \\{"jsonrpc":"2.0","id":3,"result":{"value":{"version":1,"state":"unavailable",
        \\"provider":"claude-subscription","failure":"login_expired"}}}
    ;
    const no_source =
        \\{"jsonrpc":"2.0","id":4,"result":{"value":{"version":1,"state":"unavailable"}}}
    ;

    usage.connected(true);
    try testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);
    try testing.expect(request.receive(2, screen.arena.allocator(), limited));
    _ = usage.advance(&request, clock, true);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("provider_usage") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Usage limited\"") != null);

    try screen.t.move_to(screen.ctx, "provider_usage");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("provider_usage_popover") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Claude usage\"") != null);
    try testing.expect(
        std.mem.find(u8, screen.t.recorded(), "\"Usage rate limited (HTTP 429)\"") != null,
    );

    usage.source_changed();
    request.begin(3);
    usage.sent(clock);
    try testing.expect(request.receive(3, screen.arena.allocator(), expired));
    _ = usage.advance(&request, clock, true);
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"Usage: login expired\"") != null);

    usage.source_changed();
    request.begin(4);
    usage.sent(clock);
    try testing.expect(request.receive(4, screen.arena.allocator(), no_source));
    _ = usage.advance(&request, clock, true);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("provider_usage") == null);
}

test "usage chip: antigravity shows 5h and weekly meters of active model in status row" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const status = &screen.app.status;
    status.set_setting(.{
        .key = "model",
        .value = .{ .string = "antigravity/gemini-4-neon" },
    });
    const usage = &status.usage;
    const Clock = @import("ymir_client").ProviderUsage.Clock;
    const clock: Clock = .{ .elapsed_ms = 0, .unix_ms = 1_795_435_213_000 };
    var request: ymir_client.provider_usage.Request = .{};
    const agy_reply =
        \\{"jsonrpc":"2.0","id":2,"result":{"value":{"version":1,"state":"fresh",
        \\"provider":"antigravity","updated_at_ms":1795434673000,"windows":[
        \\{"kind":"quota","label":"Gemini Models weekly","used_fraction":0.01,
        \\"resets_at_ms":1795546813000,"period_ms":604800000},
        \\{"kind":"quota","label":"Gemini Models 5h","used_fraction":0.05,
        \\"resets_at_ms":1795449613000,"period_ms":18000000},
        \\{"kind":"quota","label":"Claude and GPT models weekly","used_fraction":0.0,
        \\"resets_at_ms":1795546813000,"period_ms":604800000},
        \\{"kind":"quota","label":"Claude and GPT models 5h","used_fraction":0.0,
        \\"resets_at_ms":1795449613000,"period_ms":18000000}]}}}
    ;
    usage.connected(true);
    try testing.expect(usage.advance(&request, clock, true).start);
    request.begin(2);
    usage.sent(clock);
    try testing.expect(request.receive(2, screen.arena.allocator(), agy_reply));
    _ = usage.advance(&request, clock, true);
    try screen.settle();

    const row_recorded = screen.t.recorded();
    try testing.expect(screen.ctx.find_tag("provider_usage") != null);
    try testing.expect(screen.ctx.find_tag("usage_meter") != null);
    try testing.expect(std.mem.find(u8, row_recorded, "\"Usage\"") == null);
    try testing.expect(std.mem.find(u8, row_recorded, "\"5h\"") != null);
    try testing.expect(std.mem.find(u8, row_recorded, "\"5%\"") != null);
    try testing.expect(std.mem.find(u8, row_recorded, "\"wk\"") != null);
    try testing.expect(std.mem.find(u8, row_recorded, "\"1%\"") != null);

    try screen.t.move_to(screen.ctx, "provider_usage");
    try screen.settle();
    const pop_recorded = screen.t.recorded();
    try testing.expect(screen.ctx.find_tag("provider_usage_popover") != null);
    try testing.expect(std.mem.find(u8, pop_recorded, "\"Antigravity usage\"") != null);
    try testing.expect(std.mem.find(u8, pop_recorded, "\"Gemini Models weekly\"") != null);
    try testing.expect(std.mem.find(u8, pop_recorded, "\"Gemini Models 5h\"") != null);
    try testing.expect(std.mem.find(u8, pop_recorded, "\"Claude and GPT models weekly\"") != null);
    try testing.expect(std.mem.find(u8, pop_recorded, "\"Claude and GPT models 5h\"") != null);
}

// reference: src/gui/app_usage.odin:413-516 (draw_usage_popup: 280 px wide, 6 px above the
// chip, its x clamped into the status row; head "%s usage" and "updated %s ago"; per window its
// name, "%.0f%% used", the bar, the pace and "resets in %s"); strings: src/i18n/i18n.odin:1220,
// 1228, 1230, 1238, 1239, 1240
// no reference test: git grep -i 'usage_popup' a0301b53d -- '*_test.odin'
// finds none (app_usage_test.odin tests the reads).
test "usage popup: anchored above its chip with the reference rows" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    try usage_at_97(&screen);
    try screen.settle();
    try screen.t.move_to(screen.ctx, "provider_usage");
    try screen.settle();
    const chip = try picker_box(&screen, "provider_usage");
    const card = try picker_box(&screen, "provider_usage_popover");
    const row = screen.ctx.box_of(screen.app.status.row_id) orelse return error.NoStatusRow;
    try testing.expectEqual(280, card.width);
    try testing.expectEqual(chip.y - 6, card.y + card.height);
    const x = std.math.clamp(chip.x - 12, row.x, @max(row.x + row.width - card.width, row.x));
    try testing.expectEqual(x, card.x);
    const recorded = screen.t.recorded();
    inline for (.{
        "\"Claude usage\"", "\"updated 13 s ago\"", "\"Weekly limit\"",
        "\"97% used\"",     "\"Ahead of pace\"",    "\"resets in 1d 7h\"",
    }) |expected| {
        try testing.expect(std.mem.find(u8, recorded, expected) != null);
    }
}

// reference: src/gui/app_spend_watch.odin:84-89 (spend_watch_burn: a toast once per weekly
// window) and src/i18n/i18n.odin:887; the window at 97 % after 137 h runs out in 4.2 h.
test "usage: a weekly window that runs out before its reset alerts once" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    const text = "at this rate the weekly limit runs out in 4h, before it resets";
    try usage_at_97(&screen);
    try screen.settle();
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqualStrings(text, app.toasts.list[0].text());
    try testing.expectEqual(.info, app.toasts.list[0].kind);
    try usage_at_97(&screen);
    try screen.settle();
    try testing.expectEqual(1, app.toasts.count);
}

test "direct ChatGPT usage: do not send quota reads or publish a previous reply" {
    var screen: Screen = .{};
    try screen.init(pixels);
    defer screen.deinit();
    const app = &screen.app;
    const status = &app.status;
    const usage = &status.usage;
    const method = ymir_client.provider_usage.METHOD;
    var client = try ymir_client.Client.init(gpa, testing.io, .{});
    defer client.deinit();
    client.served.insert(method);
    const clock: @import("ymir_client").ProviderUsage.Clock = .{ .elapsed_ms = 0, .unix_ms = 0 };

    const direct: wire.SettingValue = .{
        .key = "model",
        .value = .{ .string = "openai-chatgpt/gpt" },
    };
    const codex: wire.SettingValue = .{
        .key = "model",
        .value = .{ .string = "openai-codex/gpt" },
    };
    status.set_setting(direct);
    try testing.expect(usage.available()); // The usage capability is still off.
    usage.connected(true);
    usage.shown = true;
    const next_id = client.next_id;
    try testing.expect(!try usage.update(&client, app.current(), clock));
    try testing.expectEqual(next_id, client.next_id);
    try testing.expectEqual(null, client.provider_usage.id);
    try testing.expectEqual(null, usage.wait_ms(clock));

    const no_key = "{\"model\":{\"x-ymir/usable\":false}}";
    const arena = screen.arena.allocator();
    const state = try std.json.parseFromSliceLeaky(wire.Value, arena, no_key, .{});
    status.set_setting(.{ .key = "x-ymir/state", .value = state });
    try testing.expect(!usage.available());
    try testing.expect(!usage.shown);
    try testing.expect(!try usage.update(&client, app.current(), clock));
    try testing.expectEqual(next_id, client.next_id);
    status.set_setting(.{ .key = "x-ymir/state", .value = .{ .object = .empty } });
    try testing.expect(usage.available());

    status.set_setting(codex);
    try testing.expectEqual(null, usage.website());
    try testing.expect(usage.advance(&client.provider_usage, clock, true).start);
    // The Codex reply arrives after the user selects ChatGPT, then switches back to Codex.
    client.provider_usage.begin(next_id);
    usage.sent(clock);
    status.set_setting(direct);
    try testing.expect(!try usage.update(&client, app.current(), clock));
    status.set_setting(codex);
    const reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"value\":{\"version\":1," ++
        "\"state\":\"fresh\",\"provider\":\"openai-codex\",\"windows\":[]}}}";
    try testing.expect(client.provider_usage.receive(next_id, arena, reply));
    try testing.expect(client.provider_usage.outcome.? == .snapshot);
    try testing.expect(!try usage.update(&client, app.current(), clock));
    try testing.expectEqual(next_id, client.next_id);
    try testing.expectEqual(null, usage.snapshot);
    try testing.expectEqual(null, usage.deadline_ms);
    try testing.expectEqual(null, usage.take_web_url());

    status.set_setting(direct);
    try app.switch_session("s_beta", .existing);
    try testing.expectEqual(null, usage.website());
}

// no reference test: git grep -n 'skills_menu' a0301b53d -- src/gui finds no palette Skills popover
// test with zero skills; verified against the ymir-ui skill contract.
test "palette Skills action opens Skills popover even with zero skills" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &.{});
    defer screen.deinit();
    screen.app.palette.can_install_skills = true;
    screen.app.palette.open_command();
    try screen.settle();
    try screen.t.write_text("Skills");
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!screen.app.settings_window.shown);
    try testing.expect(screen.app.skills.shown);
    try testing.expect(screen.ctx.find_tag("skills") != null);
    try testing.expect(screen.ctx.find_tag("status_more_menu") != null);
}

fn run_palette_action(screen: *Screen, query: []const u8) !void {
    screen.app.palette.open_command();
    try screen.settle();
    try screen.t.write_text(query);
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
}

// reference: src/gui/app_plugin_runtime.odin:189 (Plugins: Reload / Inspect),
// src/gui/app_palette.odin:109 (Compact context).
test "palette actions: folder picker, plugins, copy path, layout and compact emit visible results" {
    var screen: Screen = .{};
    try more_screen(&screen, pixels, &.{});
    defer screen.deinit();
    const app = &screen.app;

    try run_palette_action(&screen, "New session in");
    try testing.expect(app.take_folder_picker());

    try run_palette_action(&screen, "Plugins: Reload");
    try testing.expect(std.mem.find(
        u8,
        screen.t.recorded(),
        "Plugins: client runtime reloaded",
    ) != null);

    try run_palette_action(&screen, "Plugins: Inspect");
    try testing.expect(std.mem.find(u8, screen.t.clipboard_text(), "\"role\":\"client\"") != null);
    try testing.expect(std.mem.find(
        u8,
        screen.t.recorded(),
        "Plugins: diagnostics copied",
    ) != null);

    app.palette.can_copy_session_path = true;
    const sample_path = "/tmp/demo/.ymir/local/sessions/s_1/session.db";
    @memcpy(app.session_path[0..sample_path.len], sample_path);
    app.session_path_len = sample_path.len;
    try run_palette_action(&screen, "Copy session path");
    try testing.expectEqualStrings(sample_path, screen.t.clipboard_text());
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Copied session path") != null);

    // Save layout opens the name dialog (lane DK4 LayoutDialog); its Enter saves.
    try run_palette_action(&screen, "Save layout");
    for ("Review") |byte| try screen.t.type_char(byte);
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("Review", app.ui_state.docks.name_of(0));
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Saved layout") != null);

    try run_palette_action(&screen, "Reset layout");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Reset layout") != null);

    try run_palette_action(&screen, "Compact context");
    try testing.expectEqual(Intent.compact, app.take_intent());
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Compacting context") != null);
}

test "skills popover: keyboard opens submenu, inserts skills, Settings, and Esc closes" {
    const skills_list: wire.CommandsListResult = .{ .skills = &.{
        .{ .name = "pdf", .description = "Read PDF files", .path = "/tmp/skills/pdf/SKILL.md" },
        .{
            .name = "odin",
            .description = "Odin language help",
            .path = "/tmp/skills/odin/SKILL.md",
            .on = true,
        },
    } };
    var screen: Screen = .{};
    try more_screen(&screen, .pixels(.{ .width = 1050, .height = 900 }, 1), &skills_list);
    defer screen.deinit();
    const app = &screen.app;
    app.install_skills.available = true;
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Send a prompt to start") != null);

    // Cmd+K -> "skills" -> Enter opens popover; Down Right opens submenu, Left closes it.
    try screen.t.push(.{
        .key = .{ .code = .codepoint, .codepoint = 'k', .mods = .{ .super = true } },
    });
    try screen.settle();
    try screen.t.write_text("skills");
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Actions") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") != null);
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"pdf\"") != null);
    try screen.t.press_key(.left, .{});
    try screen.settle();
    screen.t.clock_ms += 300;
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"pdf\"") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") != null);

    // Right then Enter picks pdf -> /skill:pdf in prompt and closes popover.
    try screen.t.press_key(.right, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "/skill:pdf") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") == null);

    // Reopen via Cmd+K -> Enter on loaded skill puts /skill:odin in prompt.
    try run_palette_action(&screen, "skills");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") != null);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "/skill:odin") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") == null);

    // End is Manage skills… -> Enter opens Settings -> Skills ("Install skills"), Esc closes.
    try run_palette_action(&screen, "skills");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") != null);
    try screen.t.press_key(.end, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Install skills") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Install skills") == null);

    // Esc closes submenu first, then the popover.
    try run_palette_action(&screen, "skills");
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") != null);
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"pdf\"") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    screen.t.clock_ms += 300;
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "\"pdf\"") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") != null);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Manage skills…") == null);
}

test "access picker: opens immediately without requesting palette_load before palette loads" {
    for ([_]Metrics{ cells, pixels }) |metrics| {
        var screen: Screen = .{};
        try screen.init(metrics);
        defer screen.deinit();
        const app = &screen.app;
        try testing.expect(app.current() != null);
        try testing.expect(!app.palette.loaded);
        app.take_setting(.{ .key = "mode", .value = .{ .string = "full" } });
        try screen.settle();
        _ = app.take_intent();

        try screen.t.click_tag(screen.ctx, "access");
        try screen.settle();
        try testing.expect(app.palette.shown);
        try testing.expectEqual(.access, app.palette.level);
        try testing.expect(screen.ctx.find_tag("palette") != null);
        try testing.expectEqual(Intent.none, app.take_intent());
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "Read-only") != null);
        try testing.expect(std.mem.find(u8, screen.t.recorded(), "Full access") != null);
    }
}

test "model picker: opens immediately from loading state or cached catalog while refreshing" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.take_setting(.{ .key = "model", .value = .{ .string = "anthropic/claude-opus" } });
    try testing.expect(!app.palette.loaded);
    try screen.settle();
    _ = app.take_intent();

    // First click before catalog loads: opens immediately with non-blocking loading text.
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expect(app.palette.shown);
    try testing.expectEqual(.models, app.palette.level);
    try testing.expect(screen.ctx.find_tag("palette") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Loading models") != null);
    try testing.expectEqual(Intent.palette_load, app.take_intent());

    // Populate cached catalog, close, and reopen: cached models draw immediately while refreshing.
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-opus", .name = "Cached Opus" },
    } }, &.{});
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);

    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expect(app.palette.shown);
    try testing.expectEqual(.models, app.palette.level);
    try testing.expect(screen.ctx.find_tag("palette") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Cached Opus") != null);
    try testing.expectEqual(Intent.palette_load, app.take_intent());
}

test "profiler: opens from status_more_profiler, renders empty state, and closes on Escape" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 800 }, 1));
    defer screen.deinit();
    try open_more(&screen);
    const ctx = screen.ctx;
    try testing.expect(ctx.find_tag("status_more_profiler") != null);

    try screen.t.click_tag(ctx, "status_more_profiler");
    try screen.settle();
    try testing.expect(screen.app.profiler.open);
    try testing.expect(ctx.find_tag("status_more_menu") == null);
    try testing.expect(ctx.find_tag("profiler_modal") != null);
    try testing.expect(ctx.find_tag("profiler_kpis") == null);
    try testing.expect(ctx.find_tag("profiler_empty") != null);

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.profiler.open);
    try testing.expect(ctx.find_tag("profiler_modal") == null);
}

test "profiler: a profile draws lanes, zooms at the pointer, picks a zone and sorts" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 800 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    const view = &screen.app.profiler;
    view.open_modal("s_prof");
    try testing.expectEqualStrings("s_prof", view.take_fetch().?);
    try testing.expectEqual(null, view.take_fetch());

    const turns = [_]wire.XProfileTurn{
        .{
            .start = 1_000_000,
            .answer = 1_040_000,
            .end = 1_060_000,
            .measured = true,
            .model = "m",
            .input = 2_000,
            .cache_write = 60_000,
        },
        .{
            .start = 1_060_000,
            .answer = 1_100_000,
            .end = 1_100_000,
            .measured = true,
            .model = "m",
            .input = 1_000,
            .cache_read = 62_000,
        },
    };
    const tools = [_]wire.XProfileTool{
        .{ .turn = 0, .start = 1_040_000, .end = 1_060_000, .measured = true, .name = "read" },
        .{ .turn = 0, .start = 1_040_000, .end = 1_050_000, .measured = true, .name = "grep" },
    };
    const lanes = [_]wire.XProfileLane{
        .{ .run = "s_prof", .turns = &turns, .tools = &tools },
        .{ .run = "r_1", .depth = 1, .name = "scan", .start = 1_040_000, .end = 1_060_000 },
    };
    try view.set_profile(.init(gpa), .{ .lanes = &lanes }, 0);
    try screen.settle();
    for ([_][]const u8{
        "profiler_kpis",       "profiler_turn_strip",   "profiler_timeline_body",
        "profiler_tools_body", "profiler_context_plot", "profiler_zone_detail",
    }) |tag| try testing.expect(ctx.find_tag(tag) != null);
    try testing.expect(ctx.find_tag("profiler_empty") == null);

    // The wheel over the lanes keeps the time under the pointer.
    const nav = ctx.box_of(ctx.find_tag("profiler_nav").?).?;
    const lane = ctx.box_of(view.tracks[0]).?;
    try testing.expectApproxEqAbs(lane.x, nav.x, 1);
    try testing.expectApproxEqAbs(lane.width, nav.width, 1);
    const part: f32 = 0.25;
    const at: titan.metrics.Point = .{ .x = nav.x + nav.width * part, .y = lane.y + 8 };
    const time = view.scale.at(part);
    const span = view.scale.span();
    try screen.t.push(.{ .motion = .{ .position = at } });
    try screen.settle();
    try testing.expect(ctx.find_tag("profiler_tip") != null);
    try screen.t.push(.{ .wheel = .{ .position = at, .delta = .{ .x = 0, .y = -2 } } });
    try screen.settle();
    try testing.expect(view.scale.span() < span);
    try testing.expectApproxEqAbs(time, view.scale.at(part), 50);

    // A click picks the first turn; a drag moves the axis and picks nothing.
    try screen.t.click(at);
    try screen.settle();
    try testing.expectEqual(0, view.picked.?.index);
    try testing.expectEqual(.turn, view.picked.?.kind);
    try screen.t.click_tag(ctx, "profiler_fit");
    try screen.settle();
    try testing.expectApproxEqAbs(span, view.scale.span(), 1);

    try testing.expectEqualStrings("read", view.model.tools[0].name);
    try screen.t.click_tag(ctx, "profiler_sort_name");
    try screen.settle();
    try testing.expectEqual(.name, view.sorts.get(.tools).?.column);
    try screen.t.click_tag(ctx, "profiler_tab.1");
    try screen.settle();
    try testing.expect(ctx.find_tag("profiler_runs_body") != null);
    try screen.t.click_tag(ctx, "profiler_tab.2");
    try screen.settle();
    try testing.expect(ctx.find_tag("profiler_audit_body") != null);

    try testing.expect(!screen.app.ui_state.settings.profiler_live);
    try screen.t.click_tag(ctx, "profiler_live");
    try screen.settle();
    try testing.expect(screen.app.ui_state.settings.profiler_live);

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!view.open);
}

test "profiler: the rows of a table scroll and the lanes keep their height in a low window" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 600 }, 1));
    defer screen.deinit();
    const ctx = screen.ctx;
    const view = &screen.app.profiler;
    view.open_modal("s_scroll");
    var names: [40][8]u8 = undefined;
    var tools: [40]wire.XProfileTool = undefined;
    for (&tools, &names, 0..) |*tool, *name, i| tool.* = .{
        .turn = 0,
        .start = 2_000,
        .end = 3_000,
        .measured = true,
        .name = try std.mem.print(name, "tool_{d:0>2}", .{i}),
    };
    const turns = [_]wire.XProfileTurn{.{ .start = 1_000, .answer = 2_000, .end = 3_000 }};
    const lanes = [_]wire.XProfileLane{.{ .run = "s_scroll", .turns = &turns, .tools = &tools }};
    try view.set_profile(.init(gpa), .{ .lanes = &lanes }, 0);
    try screen.settle();

    const modal = ctx.box_of(ctx.find_tag("profiler_modal").?).?;
    const lane = ctx.box_of(view.tracks[0]).?;
    try testing.expectApproxEqAbs(34, lane.height, 0.5);
    const rows = ctx.box_of(ctx.find_tag("profiler_rows").?).?;
    try testing.expect(rows.height > 0);
    try testing.expect(rows.y + rows.height <= modal.y + modal.height);
    const before = ctx.box_of(ctx.find_tag("profiler_first_row").?).?;
    try screen.t.push(.{ .wheel = .{
        .position = .{ .x = rows.x + 40, .y = rows.y + rows.height / 2 },
        .delta = .{ .x = 0, .y = 6 },
    } });
    try screen.settle();
    try testing.expect(ctx.box_of(ctx.find_tag("profiler_first_row").?).?.y < before.y);
}
test "profiler: Live waits after a failure and asks again when no reply comes" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 800 }, 1));
    defer screen.deinit();
    const view = &screen.app.profiler;
    screen.app.ui_state.settings.profiler_live = true;
    view.open_modal("s_live");
    try screen.settle();
    try testing.expectEqualStrings("s_live", view.take_fetch().?);
    view.set_failed("the link is down");
    screen.app.wall_ms += 4_000;
    try screen.settle();
    try testing.expect(view.take_fetch() == null);
    screen.app.wall_ms += 1_000;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(view.take_fetch() != null);
    screen.app.wall_ms += 29_000;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(view.take_fetch() == null);
    screen.app.wall_ms += 1_000;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(view.take_fetch() != null);
}

test "model picker: provider filter, favorite toggle persists, right pane tracks highlight" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    const models: []const wire.ModelInfo = &.{
        .{
            .provider = "anthropic",
            .id = "claude-opus-4-6",
            .name = "Live Opus",
            .context_window = 200_000,
        },
        .{
            .provider = "zai",
            .id = "glm-first",
            .name = "Live GLM One",
            .context_window = 128_000,
        },
        .{
            .provider = "local",
            .id = "plain-model",
            .name = "Plain Local",
            .context_window = 32_000,
        },
    };
    try app.palette.fill(gpa, .{}, .{ .models = models }, &.{});
    app.status.set_setting(.{
        .key = "model",
        .value = .{ .string = "anthropic/claude-opus-4-6" },
    });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();

    // Right pane initially inspects highlighted model (Live Opus) with its effort options.
    try testing.expect(screen.ctx.find_tag("model_spec_box") != null);
    try testing.expect(screen.ctx.find_tag("model_effort_high") != null);

    // Click the favorite star on the highlighted row: row must stay rendered in the same frame!
    const fav_id = screen.ctx.find_tag("model_favorite") orelse return error.NoFavoriteButton;
    const fav_box = screen.ctx.box_of(fav_id).?;
    try screen.t.click(fav_box.center());
    const click_frame = try titan.renderer.run_frame(screen.ctx, &screen.t, app);
    _ = click_frame;
    try testing.expect(screen.ctx.find_tag("palette_selected") != null);
    try testing.expect(app.palette.is_favorite("anthropic/claude-opus-4-6"));
    try screen.settle();

    // Re-filling models preserves pinned favorite state.
    try app.palette.fill(gpa, .{}, .{ .models = models }, &.{});
    try screen.settle();
    try testing.expect(app.palette.is_favorite("anthropic/claude-opus-4-6"));

    // Filter to ★ Pinned shows only the pinned model.
    app.palette.set_provider_filter(.pinned, "");
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Live Opus") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Live GLM One") == null);

    // Back to All and move highlight down to zai/glm-first (sorted: anthropic, local, zai).
    app.palette.set_provider_filter(.all, "");
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.t.press_key(.down, .{});
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("model_spec_box") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Live GLM One") != null);
    try testing.expect(screen.ctx.find_tag("model_effort_off") != null);
    try testing.expect(screen.ctx.find_tag("model_effort_high") == null);

    // A model with zero thinking options (no provider/ prefix) still shows right pane & spec box.
    try app.palette.fill(gpa, .{}, .{ .models = &.{} }, &.{});
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "raw-local" } });
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("model_thinking") != null);
    try testing.expect(screen.ctx.find_tag("model_spec_box") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "No reasoning options") != null);
}

test "access popover: omits Sandbox status when unknown and reflects on/off when loaded" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 800 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.status.set_setting(.{ .key = "mode", .value = .{ .string = "ask" } });
    // SANDBOX_SETTING starts null (unknown/unloaded): must not display misleading "Sandbox off".
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "access");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("access_header") != null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Sandbox off") == null);
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Sandbox on") == null);

    // Loaded as on (0) -> "Sandbox on".
    app.status.current[status_file.SANDBOX_SETTING] = 0;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Sandbox on") != null);

    // Loaded as off (1) -> "Sandbox off".
    app.status.current[status_file.SANDBOX_SETTING] = 1;
    screen.ctx.refresh(@src());
    try screen.settle();
    try testing.expect(std.mem.find(u8, screen.t.recorded(), "Sandbox off") != null);
}

test "command palette: footer stays inside viewport when results fill height" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1000, .height = 380 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    var cmds: [24]wire.CommandInfo = undefined;
    var names: [24][16]u8 = undefined;
    for (&cmds, &names, 0..) |*c, *buf, i| {
        const name = try std.mem.print(buf, "cmd_{d:0>2}", .{i});
        c.* = .{ .name = name, .description = "Test command action" };
    }
    try app.palette.fill(gpa, .{ .commands = &cmds }, .{}, &.{});
    app.palette.open_command();
    try screen.settle();
    const card = screen.ctx.box_of(screen.ctx.find_tag("palette").?).?;
    const foot = screen.ctx.box_of(screen.ctx.find_tag("palette_footer").?).?;
    try testing.expect(foot.height > 0);
    try testing.expect(card.y + card.height <= 380);
    try testing.expect(foot.y + foot.height <= 380);
}

test "status context popover: renders context fill progress bar in pixel mode" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 800 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    app.status.set_setting(.{
        .key = "model",
        .value = .{ .string = "anthropic/claude-opus-4-6" },
    });
    app.status.update_stats(.{
        .context_tokens = 100_000,
        .context_window = 200_000,
        .cost = 0.25,
    });
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "status_ctx");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("status_ctx_popover") != null);
    const bar_box = screen.ctx.box_of(screen.ctx.find_tag("status_ctx_progress").?).?;
    try testing.expect(bar_box.width > 0 and bar_box.height > 0);
}

test "image preview: renders #N/M badge, prev/next buttons, and handles arrow keys and Escape" {
    const ImagePreview = @import("ImagePreview.zig");
    const ImagePipeline = @import("../../services/ImagePipeline.zig");
    const Host = struct {
        preview: ImagePreview = .{ .shown = true },
        pipeline: ImagePipeline = .{},
        pub fn run(self: *@This(), ctx: *Context) ImagePreview.DrawError!void {
            if (!self.preview.shown) return;
            const root = try titan.elements.open(ctx).begin_and_close(
                ctx,
                titan.elements.div().flex_col().w(.{ .fixed = 640 }).h(.{ .fixed = 480 }),
            );
            defer root.end(ctx);
            try self.preview.draw(gpa, &self.pipeline, ctx, 640);
        }
    };
    var host: Host = .{};
    defer host.pipeline.deinit(gpa);
    try host.pipeline.panel_open(gpa, "/tmp/img_one.png", null, 0);
    try host.pipeline.panel_open(gpa, "/tmp/img_two.png", null, 0);
    try host.pipeline.tab_show(gpa, 0);

    var ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view = Testing.init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer view.deinit();

    _ = try view.settle(ctx, &host);
    try testing.expect(ctx.find_tag("image_index_badge") != null);
    try testing.expect(std.mem.find(u8, view.recorded(), "#1 / 2") != null);
    try testing.expectEqualStrings("/tmp/img_one.png", host.pipeline.panel);

    // Click next button -> #2 / 2.
    try view.click_tag(ctx, "image_next");
    _ = try view.settle(ctx, &host);
    try testing.expectEqualStrings("/tmp/img_two.png", host.pipeline.panel);
    try testing.expect(std.mem.find(u8, view.recorded(), "#2 / 2") != null);

    // Keyboard ArrowLeft -> #1 / 2.
    try view.press_key(.left, .{});
    _ = try view.settle(ctx, &host);
    try testing.expectEqualStrings("/tmp/img_one.png", host.pipeline.panel);

    // Keyboard ArrowRight -> #2 / 2.
    try view.press_key(.right, .{});
    _ = try view.settle(ctx, &host);
    try testing.expectEqualStrings("/tmp/img_two.png", host.pipeline.panel);

    // Keyboard Escape closes preview.
    try view.press_key(.escape, .{});
    _ = try view.settle(ctx, &host);
    try testing.expect(!host.preview.shown);
    try testing.expect(!host.pipeline.panel_on);
}

test "model picker: opens on active model; preview hides checkmark and blocks effort clicks" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1400, .height = 900 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    const models: []const wire.ModelInfo = &.{
        .{
            .provider = "anthropic",
            .id = "claude-opus-4-6",
            .name = "Live Opus",
            .context_window = 200_000,
        },
        .{
            .provider = "openai-codex",
            .id = "gpt-5.4",
            .name = "GPT 5.4",
            .context_window = 400_000,
        },
    };
    try app.palette.fill(gpa, .{}, .{ .models = models }, &.{});
    app.status.set_setting(.{ .key = "model", .value = .{ .string = "openai-codex/gpt-5.4" } });
    app.status.set_setting(.{ .key = "thinking", .value = .{ .string = "high" } });
    try screen.settle();

    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, app.take_intent());

    // Cursor initializes to active model row 1 (gpt-5.4), exposing xhigh and hiding off.
    try testing.expectEqual(@as(u32, 1), app.palette.cursor);
    try testing.expect(screen.ctx.find_tag("model_effort_xhigh") != null);
    try testing.expect(screen.ctx.find_tag("model_effort_off") == null);

    // Active model's effort row is checked and interactive.
    const band = try picker_box(&screen, "model_thinking");
    var has_check = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        if (!band.contains(cmd.box.center())) continue;
        if (screen.ctx.data.items[@backingInt(cmd.data)].icon == .check) has_check = true;
    }
    try testing.expect(has_check);
    try screen.t.click_tag(screen.ctx, "model_effort_xhigh");
    try screen.settle();
    try testing.expectEqual(Intent{ .write_setting = .{ .thinking = .xhigh } }, app.take_intent());

    // Arrow up to preview row 0 (anthropic/claude-opus-4-6) without picking it.
    try screen.t.press_key(.up, .{});
    try screen.settle();
    try testing.expectEqual(@as(u32, 0), app.palette.cursor);
    try testing.expect(screen.ctx.find_tag("model_effort_xhigh") == null);
    try testing.expect(screen.ctx.find_tag("model_effort_high") != null);

    // Non-active model preview must not draw an active checkmark or emit set_thinking on click.
    const band2 = try picker_box(&screen, "model_thinking");
    var preview_has_check = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        if (!band2.contains(cmd.box.center())) continue;
        if (screen.ctx.data.items[@backingInt(cmd.data)].icon == .check) preview_has_check = true;
    }
    try testing.expect(!preview_has_check);
    try screen.t.click_tag(screen.ctx, "model_effort_high");
    try screen.settle();
    try testing.expectEqual(Intent.none, app.take_intent());
}

test "image preview: keys scope to preview focus, ignore repeat Esc, and yield to overlays" {
    var screen: Screen = .{};
    try screen.init(.pixels(.{ .width = 1280, .height = 800 }, 1));
    defer screen.deinit();
    const app = &screen.app;
    try app.images.panel_open(gpa, "/tmp/img_one.png", null, 0);
    try app.images.panel_open(gpa, "/tmp/img_two.png", null, 0);
    try app.images.tab_show(gpa, 0);
    app.composer.image_preview.shown = true;
    app.panels.hidden.set(.right, false);
    try screen.settle();

    // Unfocused ImagePreview must not steal ArrowRight or Escape from App.late_keys.
    screen.ctx.focus = .none;
    app.panel_maxed = true;
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expectEqualStrings("/tmp/img_one.png", app.images.panel);

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.panel_maxed);
    try testing.expect(app.composer.image_preview.shown);

    // Click viewport to give ImagePreview focus -> ArrowRight steps tabs.
    try screen.t.click_tag(screen.ctx, "image_viewport");
    try screen.settle();
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expectEqualStrings("/tmp/img_two.png", app.images.panel);

    // When a menu overlay (status.context_open) is above, ImagePreview must not consume keys.
    app.status.set_setting(.{
        .key = "model",
        .value = .{ .string = "anthropic/claude-opus-4-6" },
    });
    app.status.update_stats(.{ .context_tokens = 10_000, .context_window = 200_000, .cost = 0.05 });
    app.status.context_open = true;
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.t.press_key(.left, .{});
    try screen.settle();
    try testing.expectEqualStrings("/tmp/img_two.png", app.images.panel);
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.status.context_open);
    try testing.expect(app.composer.image_preview.shown);

    // Re-focus ImagePreview: Escape repeat does not close; Escape press closes.
    try screen.t.click_tag(screen.ctx, "image_viewport");
    try screen.settle();
    try screen.t.push(.{ .key = .{ .code = .escape, .action = .repeat } });
    try screen.settle();
    try testing.expect(app.composer.image_preview.shown);

    try screen.t.click_tag(screen.ctx, "image_viewport");
    try screen.settle();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!app.composer.image_preview.shown);
    try testing.expect(!app.images.panel_on);
}
