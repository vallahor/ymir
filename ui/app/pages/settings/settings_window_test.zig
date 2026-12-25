//! Exercise the real entry point, not an isolated instance of the page widget. Each frame goes
//! through App.run so a missing adapter, an obscured gear, or background key handling fails.
const std = @import("std");
const titan = @import("titan");
const application = @import("../../app.zig");
const palette = @import("../../layouts/overlays/palette.zig");
const testing = std.testing;
const gpa = testing.allocator;
const WIDE: titan.Metrics = .pixels(.{ .width = 1000, .height = 550 }, 1);
const NARROW: titan.Metrics = .pixels(.{ .width = 360, .height = 240 }, 1);
const NAV_WHEELS_MAX = 40;

const Screen = struct {
    app: application.App,
    ctx: *titan.Context,
    renderer: titan.testing.Testing,

    fn workspace(s: *Screen) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        s.ctx = try titan.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.renderer = .init(gpa, WIDE);
        errdefer s.renderer.deinit();
        try s.settle();
    }

    fn init(s: *Screen) !void {
        try s.workspace();
        errdefer s.deinit();
        try s.app.set_sessions(&.{.{ .id = "s_settings", .title = "Draft", .status = .idle }});
        try s.app.set_current("s_settings");
        s.app.composer.set_text("Keep my draft");
        try s.settle();
        try s.click("side_settings");
        try testing.expect(s.has("settings_window"));
        try testing.expectEqual(.palette_load, s.app.take_intent());
    }

    fn deinit(s: *Screen) void {
        s.renderer.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn settle(s: *Screen) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.renderer.click_tag(s.ctx, tag);
        try s.settle();
    }

    fn press(s: *Screen, key: titan.event.KeyCode) !void {
        try s.renderer.press_key(key, .{});
        try s.settle();
    }

    fn query(s: *Screen, text: []const u8) !void {
        try s.renderer.type_char('/');
        try s.renderer.write_text(text);
        try s.settle();
    }

    fn has(s: *const Screen, tag: []const u8) bool {
        return s.ctx.find_tag(tag) != null;
    }

    fn shows(s: *Screen, text: []const u8) bool {
        return std.mem.find(u8, s.renderer.recorded(), text) != null;
    }

    /// `text` drawn as one run of wrapped lines: the text commands joined with spaces.
    fn shows_wrapped(s: *const Screen, text: []const u8) !bool {
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);
        for (s.ctx.commands.items) |command| {
            if (command.z != titan.layer.Layer.modal.z() or command.kind != .text) continue;
            const span = command.kind.text.text;
            try joined.appendSlice(gpa, s.ctx.text.items[span.start..][0..span.len]);
            try joined.append(gpa, ' ');
        }
        return std.mem.find(u8, joined.items, text) != null;
    }

    fn rect(s: *const Screen, tag: []const u8) !titan.metrics.Rect {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        if (s.ctx.box_of(id)) |box| return box;
        // Levi creates its own text IDs. The draw command keeps the label's UI ID and bounds.
        for (s.ctx.commands.items) |item| {
            if (item.kind != .text or item.data == .none) continue;
            if (s.ctx.data.items[@backingInt(item.data)].id == id) return item.box;
        }
        return error.TagNotFound;
    }

    fn text_rect(
        s: *const Screen,
        text: []const u8,
        bounds: titan.metrics.Rect,
    ) !titan.metrics.Rect {
        for (s.ctx.commands.items) |command| {
            if (command.z != titan.layer.Layer.modal.z()) continue;
            if (command.kind != .text or !bounds.contains(command.box.center())) continue;
            const span = command.kind.text.text;
            const bytes = s.ctx.text.items[span.start..][0..span.len];
            if (std.mem.eql(u8, text, bytes)) return command.box;
        }
        std.debug.print("no text {s} in {any}\n", .{ text, bounds });
        return error.TextNotFound;
    }

    fn on_screen(s: *const Screen, tag: []const u8) !void {
        const box = try s.rect(tag);
        errdefer std.debug.print("not on the screen: {s} {any}\n", .{ tag, box });
        const size = s.renderer.frame_metrics.size;
        try testing.expect(box.width > 0 and box.height > 0);
        try testing.expect(box.x >= 0 and box.y >= 0);
        try testing.expect(box.x + box.width <= size.width);
        try testing.expect(box.y + box.height <= size.height);
    }

    /// Clicks the nav button `tag`; the nav scrolls until the button shows.
    fn nav(s: *Screen, tag: []const u8) !void {
        for ([_]f32{ 1, -1 }) |down| {
            for (0..NAV_WHEELS_MAX) |_| {
                if (s.has(tag)) return s.click(tag);
                try s.renderer.push(.{ .wheel = .{
                    .position = (try s.rect("settings_nav")).center(),
                    .delta = .{ .x = 0, .y = down },
                } });
                try s.settle();
            }
        }
        return error.TagNotFound;
    }

    /// Scrolls `settings_rows` until `tag` lies inside its viewport.
    fn scroll_to(s: *Screen, tag: []const u8) !void {
        const margin: f32 = 2;
        for (0..120) |_| {
            const rows = try s.rect("settings_rows");
            const box = try s.rect(tag);
            const top_ok = box.y >= rows.y + margin;
            const bot_ok = box.y + box.height <= rows.y + rows.height - margin;
            if (top_ok and bot_ok) return;
            const delta: f32 = if (!top_ok) -3 else 3;
            try s.renderer.push(.{ .wheel = .{
                .position = rows.center(),
                .delta = .{ .x = 0, .y = delta },
            } });
            try s.settle();
        }
        return error.TagNotFound;
    }

    /// Scrolls `settings_rows` until an exact `text` command lies inside it.
    fn scroll_to_text(s: *Screen, text: []const u8) !titan.metrics.Rect {
        for ([_]f32{ 3, -3 }) |down| {
            for (0..120) |_| {
                const rows = try s.rect("settings_rows");
                for (s.ctx.commands.items) |command| {
                    if (command.z != titan.layer.Layer.modal.z()) continue;
                    if (command.kind != .text or !rows.contains(command.box.center())) continue;
                    const span = command.kind.text.text;
                    const bytes = s.ctx.text.items[span.start..][0..span.len];
                    if (std.mem.eql(u8, text, bytes)) return command.box;
                }
                try s.renderer.push(.{ .wheel = .{
                    .position = rows.center(),
                    .delta = .{ .x = 0, .y = down },
                } });
                try s.settle();
            }
        }
        return error.TextNotFound;
    }

    /// Scrolls `settings_rows` until `text` appears in modal draw commands.
    fn scroll_to_wrapped(s: *Screen, text: []const u8) !bool {
        if (try s.shows_wrapped(text)) return true;
        for ([_]f32{ 3, -3 }) |down| {
            for (0..120) |_| {
                try s.renderer.push(.{ .wheel = .{
                    .position = (try s.rect("settings_rows")).center(),
                    .delta = .{ .x = 0, .y = down },
                } });
                try s.settle();
                if (try s.shows_wrapped(text)) return true;
            }
        }
        return false;
    }

    fn take_write(s: *Screen) !palette.Write {
        const action = s.app.take_intent();
        if (action != .write_setting) return error.MissingWrite;
        return s.app.palette.write_of(action.write_setting) orelse error.MissingWrite;
    }
};

test "settings window: the modal has equal insets and keeps the workspace behind it" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    for ([_]titan.Metrics{ WIDE, NARROW }) |metrics| {
        s.renderer.frame_metrics = metrics;
        try s.settle();
        const root = try s.rect("settings_window");
        try testing.expect(root.y > 0);
        try testing.expectEqual(root.y, root.x);
        try testing.expectEqual(root.y, metrics.size.width - root.x - root.width);
        try testing.expectEqual(root.y, metrics.size.height - root.y - root.height);
        for ([_][]const u8{
            "settings_header",  "settings_close", "settings_search", "settings_nav",
            "settings_content", "settings_page",  "settings_rows",
        }) |tag| try s.on_screen(tag);
        try testing.expect(s.has("composer") and !s.has("palette_body"));
        // The sidebar stays in the workspace behind the scrim.
        if (metrics.size.width == WIDE.size.width) try s.on_screen("sidebar");
        if (s.has("sidebar")) try testing.expect(root.x > 0);
        // The card rows are taller than the narrow window: the Thinking row is below the fold.
        // The reference notes of the General rows (src/i18n/i18n.odin:1962) are long: in the
        // wide window, the rows scroll until the Thinking row shows inside the window.
        if (metrics.size.height == WIDE.size.height) {
            for (0..NAV_WHEELS_MAX) |_| {
                const box = try s.rect("thinking");
                if (box.y + box.height <= metrics.size.height) break;
                try s.renderer.push(.{ .wheel = .{
                    .position = (try s.rect("settings_rows")).center(),
                    .delta = .{ .x = 0, .y = 1 },
                } });
                try s.settle();
            }
            try s.on_screen("thinking");
            // reference: src/gui/app_thinking_levels.odin:114 (the row is set_thinking,
            // src/i18n/i18n.odin:2064) and :80 (thinking_select: unset is "adaptive (default)")
            try testing.expect(!s.shows("Thinking level"));
            try testing.expect(s.shows("\"Thinking\""));
            try testing.expect(s.shows("adaptive (default)"));
        } else try testing.expect(s.has("thinking"));
    }
}

test "settings window: default size, 1440px left-aligned cap, and narrow header clearance" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const settings_mod = @import("settings_window.zig");
    for ([_]titan.Metrics{
        .pixels(.{ .width = 1920, .height = 1200 }, 1),
        .pixels(.{ .width = 1280, .height = 800 }, 1),
    }) |metrics| {
        s.renderer.frame_metrics = metrics;
        try s.settle();
        const root = try s.rect("settings_window");
        const margin: f32 = @floatFromInt(metrics.space(settings_mod.modal_inset(&metrics)));
        try testing.expectEqual(settings_mod.MODAL_DEFAULT_W, root.width);
        try testing.expectEqual(settings_mod.MODAL_DEFAULT_H, root.height);
        try testing.expect(!s.has("settings_default_size"));
        try testing.expect(root.x >= margin);
        try testing.expect(root.y >= margin);
        try testing.expectEqual((metrics.size.width - root.width) / 2, root.x);
        try testing.expectEqual((metrics.size.height - root.height) / 2, root.y);
        const rows_box = try s.rect("settings_rows");
        const pad: f32 = @floatFromInt(metrics.px_u16(24, 1));
        const col_box = try s.rect("settings_column");
        try testing.expectEqual(rows_box.x + pad, col_box.x);
        try testing.expectEqual(rows_box.width - 2 * pad, col_box.width);
    }
    // Very wide modal: content caps at 2 x 720 logical px (1440), aligned left across pages.
    const wide_frame: titan.Metrics = .pixels(.{ .width = 2000, .height = 1200 }, 1);
    s.renderer.frame_metrics = wide_frame;
    s.app.client_settings.settings_w = 1860;
    s.app.client_settings.settings_h = 1000;
    for ([_]?@import("settings_index.zig").Page{ .general, .providers, null }) |page| {
        s.app.settings_window.schema_page = page;
        try s.settle();
        const rows_box = try s.rect("settings_rows");
        const pad: f32 = @floatFromInt(wide_frame.px_u16(24, 1));
        const col_box = try s.rect("settings_column");
        try testing.expectEqual(rows_box.x + pad, col_box.x);
        try testing.expectEqual(settings_mod.CONTENT_WIDTH_MAX - 2 * pad, col_box.width);
    }
    // Small window: fits inside the frame with its inset and clears window controls (S5).
    s.app.client_settings.settings_w = settings_mod.MODAL_DEFAULT_W;
    s.app.client_settings.settings_h = settings_mod.MODAL_DEFAULT_H;
    s.app.settings_window.schema_page = .general;
    s.renderer.frame_metrics = NARROW;
    s.ctx.title_inset = 72;
    try s.settle();
    const small = try s.rect("settings_window");
    try testing.expect(small.x > 0 and small.y > 0);
    try testing.expect(small.x + small.width <= NARROW.size.width);
    try testing.expect(small.y + small.height <= NARROW.size.height);
    const title_box = try s.rect("settings_title");
    try testing.expect(title_box.x >= small.x + s.ctx.title_inset);
    const small_rows = try s.rect("settings_rows");
    const small_pad: f32 = @floatFromInt(NARROW.px_u16(24, 1));
    const small_col = try s.rect("settings_column");
    try testing.expectEqual(small_rows.x + small_pad, small_col.x);
    try testing.expectEqual(small_rows.width - 2 * small_pad, small_col.width);
}

test "settings window: the gear returns to the last page without losing the draft" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("appearance");
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);
    try s.renderer.click(.{ .x = 2, .y = 2 });
    try s.settle();
    try testing.expect(!s.has("settings_window"));
    try testing.expect(s.has("composer"));
    try testing.expect(s.shows("Keep my draft"));
    try testing.expectEqual(.none, s.app.take_intent());
    try s.click("side_settings");
    try testing.expect(s.has("settings_window"));
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);
    try testing.expectEqual(.palette_load, s.app.take_intent());
}

test "settings window: the nav lists every page in its group; narrow shows the icons" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try testing.expect(s.shows("\"Agent\"") and s.shows("\"Providers\""));
    const pages = [_][]const u8{
        "general", "appearance", "chat",      "keyboard",    "providers",
        "models",  "security",   "subagents", "code_checks",
    };
    var bottom: f32 = (try s.rect("settings_nav")).y;
    for (pages) |page| {
        const box = try s.rect(page);
        try testing.expect(box.y >= bottom);
        bottom = box.y + box.height;
    }
    try s.click("appearance");
    try testing.expect(s.has("theme") and !s.has("model"));
    const before = try s.rect("settings_nav");
    s.renderer.frame_metrics = NARROW;
    try s.settle();
    try testing.expect((try s.rect("settings_nav")).width < before.width);
    try testing.expect(s.shows("icon=layout_grid") and !s.shows("\"Agent\""));
    try s.nav("security");
    try testing.expect(s.has("mode") and !s.has("theme"));
    try testing.expectEqual(.none, s.app.take_intent());
}

test "settings window: nav pages are inset round cards; icons and headings start 8 px in them" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const nav = try s.rect("settings_nav");
    const general = try s.rect("general");
    try testing.expectEqual(nav.x + 8, general.x);
    const vbar = titan.scroll.VerticalBar.gutter_width(s.ctx);
    try testing.expectEqual(nav.width - 16 - vbar, general.width);
    try testing.expectEqual(30, general.height);
    const frame = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    var icon_x: ?f32 = null;
    var heading_x: ?f32 = null;
    var radius: ?f32 = null;
    var label_x: ?f32 = null;
    for (frame.commands) |*cmd| switch (cmd.kind) {
        .rectangle => |fill| if (std.meta.eql(cmd.box, general)) {
            radius = fill.radius;
        },
        .text => |label| {
            const data = frame.user_data(cmd) orelse continue;
            const bytes = frame.bytes(label.text);
            if (general.contains(cmd.box.center())) {
                if (data.icon != .none) icon_x = cmd.box.x else label_x = cmd.box.x;
            }
            // The General page also has a row named Agent. Measure the navigation heading.
            if (nav.contains(cmd.box.center()) and std.mem.eql(u8, bytes, "Agent")) {
                try testing.expectEqual(null, heading_x);
                heading_x = cmd.box.x;
            }
        },
        else => {},
    };
    // The selected page's fill is a 6 px round card; its icon starts 8 px in, the title a
    // fixed gap after it, and a group heading where the icons start.
    try testing.expectEqual(6, radius.?);
    try testing.expectEqual(general.x + 8, icon_x.?);
    try testing.expect(label_x.? > icon_x.? + 8);
    try testing.expectEqual(icon_x.?, heading_x.?);
}

test "settings window: search pixel geometry and slash shortcut" {
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        // Device density must not change the layout at a fixed logical size and UI scale.
        s.renderer.frame_metrics = WIDE.with_density(density);
        try s.settle();

        const nav = try s.rect("settings_nav");
        const field = try s.rect("settings_search");
        const top = field.y - nav.y;
        const left = field.x - nav.x;
        const right = nav.x + nav.width - (field.x + field.width);
        try testing.expectEqual(208, nav.width);
        try testing.expectEqual(8, top);
        try testing.expectEqual(top, left);
        try testing.expectEqual(top, right);
        try testing.expectEqual(32, field.height);
        try testing.expectEqual((try s.rect("general")).x, field.x);

        // Keep the command golden local to the field, not to the surrounding window.
        const icon = try s.rect("settings_search_icon");
        const placeholder = try s.text_rect("Search settings", field);
        const hint = try s.rect("settings_search_hint");
        const left_inset = icon.x - field.x;
        const right_inset = field.x + field.width - (hint.x + hint.width);
        try testing.expectEqual(8, left_inset);
        try testing.expectEqual(left_inset, right_inset);
        const Rect = titan.metrics.Rect;
        const Point = titan.metrics.Point;
        try testing.expectEqual(Rect{
            .x = field.x + 8,
            .y = field.y + 10,
            .width = 12,
            .height = 12,
        }, icon);
        try testing.expectEqual(Rect{
            .x = field.x + 30,
            .y = field.y + 8,
            .width = 120,
            .height = 16,
        }, placeholder);
        try testing.expectEqual(Rect{
            .x = field.x + 176,
            .y = field.y + 8,
            .width = 8,
            .height = 16,
        }, hint);
        // All three commands stay on the field's centerline.
        const center_y = field.center().y;
        try testing.expectEqual(Point{ .x = field.x + 14, .y = center_y }, icon.center());
        try testing.expectEqual(Point{ .x = field.x + 90, .y = center_y }, placeholder.center());
        try testing.expectEqual(Point{ .x = field.x + 180, .y = center_y }, hint.center());
        try testing.expect(s.shows("icon=search tag=settings_search_icon"));
        try testing.expect(s.shows("\"/\" tag=settings_search_hint"));

        try s.renderer.type_char('/');
        try s.settle();
        try testing.expectEqual(s.ctx.find_tag("settings_search_input").?, s.ctx.focus);
        try testing.expect(!s.has("settings_search_hint"));
        try testing.expect(!s.has("settings_hits"));
        try testing.expectEqual(placeholder, try s.text_rect("Search settings", field));

        try s.renderer.write_text("model selection");
        try s.settle();
        const query = try s.text_rect("model selection", field);
        try testing.expectEqual(placeholder.x, query.x);
        try testing.expectEqual(center_y, query.center().y);
        try testing.expect(s.has("settings_hit_selected"));
        try testing.expect(!s.has("settings_search_hint"));
        try testing.expectEqualStrings("Keep my draft", s.app.composer.text());
    }
}

test "settings window: the rail and the search hits are kit SettingsPage parts (kit tags)" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const index = @import("settings_index.zig");
    // The kit rail heading takes the group's number in its tag. Workspace is below the fold.
    var bytes: [64]u8 = undefined;
    const group: index.Group = .agent;
    const tag = try std.mem.print(&bytes, "settings_heading_{d}", .{@backingInt(group)});
    const heading = try s.rect(tag);
    const general = try s.rect("general");
    const appearance = try s.rect("appearance");
    try testing.expectApproxEqAbs(general.x, appearance.x, 1);
    try testing.expectApproxEqAbs(general.width, appearance.width, 1);
    try testing.expectApproxEqAbs(general.x, heading.x, 1);
    try testing.expect(appearance.y >= general.y + general.height);
    // The kit hit rows: the selected one, and the others by their place in the list.
    try s.query("model");
    const hit0 = try s.rect("settings_hit_selected");
    const hit1 = try s.rect("settings_hit_1");
    try testing.expect(!s.has("settings_hit_0"));
    try testing.expectApproxEqAbs(hit0.x, hit1.x, 1);
    try testing.expectApproxEqAbs(hit0.width, hit1.width, 1);
    try testing.expect(hit1.y >= hit0.y + hit0.height);
    // Narrow viewport keeps the kit rail rows aligned in the narrow rail column.
    try s.press(.escape);
    try s.press(.escape);
    s.renderer.frame_metrics = NARROW;
    try s.settle();
    const narrow_nav = try s.rect("settings_nav");
    const narrow_general = try s.rect("general");
    const narrow_appearance = try s.rect("appearance");
    const rail_narrow = titan.components.SettingsPage.RAIL_WIDTH_NARROW;
    try testing.expectApproxEqAbs(rail_narrow, narrow_nav.width, 1);
    try testing.expectApproxEqAbs(narrow_general.x, narrow_appearance.x, 1);
    try testing.expectApproxEqAbs(narrow_general.width, narrow_appearance.width, 1);
    try testing.expect(narrow_appearance.y >= narrow_general.y + narrow_general.height);
}

test "settings window: a select pads its value 8 px and ends with a chevron 6 px in" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("appearance");
    const field = try s.rect("theme");
    const value = try s.rect("theme.value");
    const chevron = try s.rect("theme.chevron");
    try testing.expect(field.contains(value.center()) and field.contains(chevron.center()));
    try testing.expectEqual(field.x + 8, value.x);
    try testing.expectEqual(14, chevron.width);
    try testing.expectEqual(field.x + field.width - 6, chevron.x + chevron.width);
    const frame = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    var outlined = false;
    for (frame.commands) |cmd| {
        if (cmd.kind != .border or !std.meta.eql(cmd.box, field)) continue;
        try testing.expectEqual(6, cmd.kind.border.radius);
        outlined = true;
    }
    try testing.expect(outlined);
}

// reference: src/gui/app_settings_test.odin:17 (test_settings_index_rows_exist)
test "settings window: search lands on security fields in their actual pages" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const destinations = .{
        .{ "Approval mode", "Security", "mode" },
    };
    inline for (destinations) |place| {
        try s.query(place[0]);
        try s.press(.enter);
        try testing.expect(s.shows("\"" ++ place[1] ++ "\" tag=settings_page"));
        try testing.expect(s.shows("\"" ++ place[0] ++ "\" tag=settings_anchor"));
        try s.on_screen(place[2]);
        try testing.expect(!s.has("palette_body"));
        try testing.expectEqual(.none, s.app.take_intent());
    }
}

test "settings window: About shows version, data folder, and collapsed licenses" {
    const expected_groups = [_][]const u8{
        "UI and rendering",
        "Fonts",
        "Icons",
        "Color palettes",
    };
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.settings_window.about = .{
        .exe_path = "/Users/alice/bin/ymir",
        .version = "0.2.0",
        .state_dir = "/Users/alice/.ymir",
        .home_dir = "/Users/alice",
    };
    for ([_]titan.Metrics{ WIDE, NARROW }) |metrics| {
        s.renderer.frame_metrics = metrics;
        s.app.settings_window.about_state = .{};
        try s.settle();
        try testing.expect(!s.has("about_credits"));
        try s.nav("about");
        try testing.expect(s.shows("\"About\" tag=settings_page"));
        try testing.expect(s.shows("0.2.0"));
        try testing.expect(!s.shows("~/bin/ymir"));
        try testing.expect(!s.shows("Zig "));
        try testing.expect(s.shows("\"Data folder\""));
        try testing.expect(!s.has("thinking"));
        // Disclosures start collapsed.
        try testing.expect(!s.shows("\"UI and rendering\""));
        try testing.expect(!s.shows("\"Installed grammars\""));
        if (std.meta.eql(metrics, WIDE)) {
            try testing.expect(s.shows("\"~/.ymir\""));
            try s.click("about_reveal_state");
            try testing.expect(s.app.settings_window.take_reveal_state());
            try testing.expect(!s.app.settings_window.take_reveal_state());
        }
        // Expand Licenses disclosure and verify every credit group renders cleanly.
        s.app.settings_window.about_state.licenses_open = true;
        try s.settle();
        const bounds = try s.rect("settings_rows");
        var seen: [expected_groups.len]bool = @splat(false);
        for (0..4 * NAV_WHEELS_MAX) |_| {
            for ([_][]const u8{
                "settings_header", "settings_search", "settings_close", "settings_nav",
                "settings_page",   "about",           "settings_rows",  "settings_content",
            }) |tag| try s.on_screen(tag);
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(gpa);
            for (s.ctx.commands.items) |cmd| {
                if (cmd.z != titan.layer.Layer.modal.z() or cmd.kind != .text) continue;
                const span = cmd.kind.text.text;
                if (joined.items.len > 0) try joined.append(gpa, ' ');
                try joined.appendSlice(gpa, s.ctx.text.items[span.start..][0..span.len]);
            }
            for (expected_groups, &seen) |group, *visible| {
                if (std.mem.find(u8, joined.items, group) != null) visible.* = true;
            }
            if (std.mem.allEqual(bool, &seen, true)) break;
            try s.renderer.push(.{ .wheel = .{
                .position = bounds.center(),
                .delta = .{ .x = 0, .y = 1 },
            } });
            try s.settle();
        }
        try testing.expect(std.mem.allEqual(bool, &seen, true));
        // Expand Grammars disclosure and verify grammar section headings appear.
        s.app.settings_window.about_state.licenses_open = false;
        s.app.settings_window.about_state.grammars_open = true;
        try s.settle();
        const grammar_texts = [_][]const u8{
            "\"Installed grammars\"", "\"Built-in grammars\"", "\"None installed\"",
        };
        var grammar_seen: [grammar_texts.len]bool = @splat(false);
        for (0..8) |step| {
            for (grammar_texts, &grammar_seen) |text, *visible| {
                if (s.shows(text)) visible.* = true;
            }
            if (std.mem.allEqual(bool, &grammar_seen, true)) break;
            try s.renderer.push(.{ .wheel = .{
                .position = bounds.center(),
                .delta = .{ .x = 0, .y = if (step < 2) -1 else 1 },
            } });
            try s.settle();
        }
        try testing.expect(std.mem.allEqual(bool, &grammar_seen, true));
        try s.nav("general");
        try testing.expect(!s.has("about_credits"));
        try testing.expect(s.has("thinking"));
        try testing.expectEqual(.none, s.app.take_intent());
    }
}

test "settings window: About lists the host's built-in grammars when expanded" {
    const wire = @import("ymir_client").wire;
    const rows = [_]wire.GrammarLicence{.{
        .name = "odin",
        .version = "d2ca8efb",
        .licence = "MIT",
        .repo = "github.com/tree-sitter-grammars/tree-sitter-odin",
    }};
    const expected = [_][]const u8{
        "Installed grammars",
        "None installed",
        "Built-in grammars",
        "odin · d2ca8efb · MIT",
        "github.com/tree-sitter-grammars/tree-sitter-odin",
    };
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.settings_window.set_grammars(&rows);
    // The host's list comes at the attach; each later open of Settings keeps it.
    s.app.settings_window.open();
    for ([_]titan.Metrics{ WIDE, NARROW }) |metrics| {
        s.renderer.frame_metrics = metrics;
        s.app.settings_window.about_state = .{};
        try s.settle();
        try s.nav("about");
        // Grammars stay hidden until expanded.
        try testing.expect(!s.shows("odin · d2ca8efb · MIT"));
        s.app.settings_window.about_state.grammars_open = true;
        try s.settle();
        const bounds = try s.rect("settings_rows");
        var seen: [expected.len]?titan.metrics.Rect = @splat(null);
        for (0..4 * NAV_WHEELS_MAX) |_| {
            for (s.ctx.commands.items) |cmd| {
                if (cmd.z != titan.layer.Layer.modal.z() or cmd.kind != .text) continue;
                const span = cmd.kind.text.text;
                const bytes = s.ctx.text.items[span.start..][0..span.len];
                for (expected, &seen, 0..) |text, *visible, idx| {
                    const box = cmd.box;
                    const narrow_repo = idx == 4 and metrics.size.width < WIDE.size.width;
                    const matched = if (narrow_repo)
                        std.mem.startsWith(u8, bytes, "…") and
                            std.mem.endsWith(u8, bytes, "tree-sitter-odin") and
                            box.x + box.width <= bounds.x + bounds.width
                    else
                        std.mem.eql(u8, text, bytes);
                    if (!matched) continue;
                    if (box.y < bounds.y or box.y + box.height > bounds.y + bounds.height) continue;
                    visible.* = box;
                }
            }
            var all = true;
            for (seen) |box| all = all and box != null;
            if (all) break;
            try s.renderer.push(.{ .wheel = .{
                .position = bounds.center(),
                .delta = .{ .x = 0, .y = 1 },
            } });
            try s.settle();
        }
        for (seen) |box| if (box == null) return error.GrammarRowNotDrawn;
        // The repository is under its row's title, at the same left edge.
        const title = seen[3].?;
        const repo = seen[4].?;
        try testing.expect(repo.y >= title.y + title.height);
        try testing.expectEqual(title.x, repo.x);
        try s.nav("general");
    }
}

test "settings window: About shows installed grammars and query licences when expanded" {
    const wire = @import("ymir_client").wire;
    const rows = [_]wire.GrammarLicence{
        .{
            .name = "c queries",
            .version = "125ca867",
            .licence = "GPL-3.0",
            .repo = "github.com/zed-industries/zed",
        },
        .{
            .name = "lua queries",
            .version = "0.1.11",
            .licence = "Apache-2.0",
            .repo = "github.com/zed-extensions/lua",
        },
        .{
            .name = "Kotlin",
            .version = "1852ea17",
            .licence = "MIT (parser); MIT (queries)",
            .repo = "github.com/fwcd/tree-sitter-kotlin",
            .installed = true,
        },
    };
    const expected = [_][]const u8{
        "Installed grammars",
        "Kotlin · 1852ea17 · MIT (parser); MIT (queries)",
        "github.com/fwcd/tree-sitter-kotlin",
        "Built-in grammars",
        "c queries · 125ca867 · GPL-3.0",
        "lua queries · 0.1.11 · Apache-2.0",
    };
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.settings_window.set_grammars(&rows);
    s.app.settings_window.open();
    s.renderer.frame_metrics = WIDE;
    try s.settle();
    try s.nav("about");
    s.app.settings_window.about_state.grammars_open = true;
    try s.settle();
    const bounds = try s.rect("settings_rows");
    var seen: [expected.len]bool = @splat(false);
    for (0..4 * NAV_WHEELS_MAX) |_| {
        for (s.ctx.commands.items) |cmd| {
            if (cmd.z != titan.layer.Layer.modal.z() or cmd.kind != .text) continue;
            const span = cmd.kind.text.text;
            const bytes = s.ctx.text.items[span.start..][0..span.len];
            for (expected, &seen) |label, *found| {
                if (!std.mem.eql(u8, label, bytes)) continue;
                const box = cmd.box;
                if (box.y < bounds.y or box.y + box.height > bounds.y + bounds.height) continue;
                found.* = true;
            }
        }
        var all = true;
        for (seen) |ok| all = all and ok;
        if (all) break;
        try s.renderer.push(.{ .wheel = .{
            .position = bounds.center(),
            .delta = .{ .x = 0, .y = 1 },
        } });
        try s.settle();
    }
    for (seen) |ok| try testing.expect(ok);
}

test "settings about: the About page draws the concise version under the Ymir title" {
    const builtin = @import("builtin");
    const version = @import("ymir_client").client.VERSION;
    const expected = if (builtin.mode == .debug) version ++ " · debug" else version;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.settings_window.set_executable("/Users/alice/bin/ymir", "/Users/alice");
    for ([_]titan.Metrics{ WIDE, NARROW }) |metrics| {
        s.renderer.frame_metrics = metrics;
        try s.settle();
        try s.nav("about");
        const page = try s.rect("settings_content");
        const row = try s.rect("about_version");
        var title: ?titan.metrics.Rect = null;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.z != titan.layer.Layer.modal.z() or cmd.kind != .text) continue;
            const span = cmd.kind.text.text;
            const bytes = s.ctx.text.items[span.start..][0..span.len];
            if (std.mem.eql(u8, bytes, "Ymir")) title = cmd.box;
        }
        const title_box = title orelse return error.TitleNotDrawn;
        var joined_buffer: [256]u8 = undefined;
        var joined: std.ArrayList(u8) = .initBuffer(&joined_buffer);
        var first: ?titan.metrics.Rect = null;
        var last: titan.metrics.Rect = undefined;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.z != titan.layer.Layer.modal.z() or cmd.kind != .text) continue;
            const line = cmd.box;
            if (line.y < title_box.y + title_box.height) continue;
            if (line.y + line.height > row.y + row.height) continue;
            if (line.x != title_box.x) continue;
            const span = cmd.kind.text.text;
            const bytes = s.ctx.text.items[span.start..][0..span.len];
            if (first != null) try joined.appendBounded(' ');
            try joined.appendSliceBounded(bytes);
            if (first == null) first = line;
            last = line;
        }
        const box = first orelse return error.VersionNotDrawn;
        try testing.expectEqualStrings(expected, joined.items);
        try testing.expect(box.width > 0 and box.height > 0);
        try testing.expect(box.x >= page.x and box.y >= page.y);
        try testing.expect(last.y + last.height <= page.y + page.height);
        try testing.expectEqual(title_box.x, box.x);
        try testing.expectEqual(title_box.x, last.x);
        try testing.expectEqual(row.y + 10 + 28 + 3, box.y);
        try testing.expectEqual(row.y + row.height, last.y + last.height + 10);
        var hairline = false;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.kind != .border) continue;
            const sides = cmd.kind.border.width;
            if (!std.meta.eql(cmd.box, row)) continue;
            if (sides.bottom >= 1 and sides.top == 0 and sides.left == 0 and sides.right == 0) {
                hairline = true;
            }
        }
        try testing.expect(hairline);
        try testing.expect(s.has("about_copy_version"));
        try s.nav("general");
    }
}

test "settings window: a sparse schema keeps every page; a page with no rows says so" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{ .key = "roots_file", .type = .string, .scopes = &.{.global} },
        .{ .key = "grammar_offer", .type = .string, .scopes = &.{.global} },
    });
    try s.settle();
    try testing.expect(s.has("general") and s.has("settings_empty"));
    try testing.expect(s.shows("No settings on this page yet"));
    try testing.expect(!s.has("settings_row") and !s.has("thinking"));
    try s.nav("projects");
    try testing.expect(s.has("roots_file") and !s.has("settings_empty"));
    try s.nav("advanced");
    try testing.expect(s.has("grammar_offer") and !s.has("roots_file"));
    try s.nav("models");
    try testing.expect(s.has("settings_empty") and !s.has("settings_row"));
    try testing.expectEqual(.none, s.app.take_intent());
}

// no reference test: git grep -niE 'settings.*(gear|draft|writable)' a0301b53d -- src/gui
test "settings window: gear needs a main session before it offers writable fields" {
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    try s.click("side_settings");
    try testing.expect(s.has("settings_window") and !s.has("palette_body"));
    try testing.expect(s.has("settings_session_note") and !s.has("settings_row"));
    try testing.expectEqual(.none, s.app.intent);
    try s.click("settings_close");
    try testing.expect(!s.has("settings_window"));
    try s.app.set_current("s_main");
    try s.app.subagents.update(.{ .session = "s_subagent", .state = "running" });
    s.app.subagents.open(0);
    try s.settle();
    try testing.expect(s.app.active_subagent_tab() != null);
    try s.click("side_settings");
    try testing.expect(s.has("settings_window") and !s.has("palette_body"));
    try testing.expect(!s.has("settings_session_note"));
    try testing.expectEqual(.palette_load, s.app.intent);
}

test "settings window: slash focuses navigation search and does not edit the prompt" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("");
    try testing.expectEqual(s.ctx.find_tag("settings_search_input").?, s.ctx.focus);
    try testing.expect(!s.has("settings_hits") and !s.has("menu_body"));
    try testing.expectEqualStrings("Keep my draft", s.app.composer.text());
}

test "settings window: Tab visits Close, search and the first page; Shift Tab returns to search" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.press(.tab);
    try testing.expectEqual(s.ctx.find_tag("settings_close").?, s.ctx.focus);
    try s.press(.tab);
    try testing.expectEqual(s.ctx.find_tag("settings_search_input").?, s.ctx.focus);
    try s.press(.tab);
    try testing.expectEqual(s.ctx.find_tag("general").?, s.ctx.focus);
    try s.renderer.press_key(.tab, .{ .shift = true });
    try s.settle();
    try testing.expectEqual(s.ctx.find_tag("settings_search_input").?, s.ctx.focus);
}

// reference: src/gui/app_settings_nav.odin:222 (settings_search over pages, sections and rows)
test "settings window: search matches page section and field titles without opening the editor" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const queries = [_][]const u8{ "aPPEarance", "permissions", "thinking" };
    // src/i18n/i18n.odin:1862 and :2064 (set_thinking)
    const titles = [_][]const u8{ "Color theme", "Approval mode", "Thinking" };
    for (queries, titles) |query, title| {
        try s.query(query);
        try testing.expect(s.has("settings_hit_selected") and s.shows(title));
        try testing.expect(!s.has("palette_body"));
        try s.press(.escape);
        try s.press(.escape);
    }
}

test "settings window: Down and Up change the selected destination and stop at either end" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("model selection");
    const first = (try s.rect("settings_hit_selected")).y;
    try s.press(.up);
    try testing.expectEqual(first, (try s.rect("settings_hit_selected")).y);
    var last = first;
    for (0..8) |_| {
        try s.press(.down);
        const y = (try s.rect("settings_hit_selected")).y;
        if (y == last) break;
        last = y;
    }
    try testing.expect(last > first);
    try s.press(.down);
    try testing.expectEqual(last, (try s.rect("settings_hit_selected")).y);
    for (0..8) |_| try s.press(.up);
    try testing.expectEqual(first, (try s.rect("settings_hit_selected")).y);
    try s.press(.enter);
    try testing.expect(s.has("settings_anchor") and s.shows("Model selection"));
    try testing.expect(!s.has("settings_hits"));
}

test "settings window: Enter or click reveals an offscreen row without writing its value" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 360, .height = 175 }, 1);
    try s.settle();
    for ([_]bool{ false, true }) |click| {
        try s.query("Search with");
        if (click) try s.click("settings_hit_selected") else try s.press(.enter);
        try s.on_screen("search");
        try s.on_screen("settings_anchor");
        try testing.expect(!s.has("settings_hits") and !s.has("palette_body"));
        try testing.expectEqual(.none, s.app.take_intent());
        try s.nav("models");
        try testing.expect(!s.has("search"));
    }
}

test "settings window: hovering a clipped hit shows its complete title and page until departure" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("increase effort");
    try testing.expect(!s.has("settings_hit_detail"));
    try s.renderer.move_to(s.ctx, "settings_hit_selected");
    try s.settle();
    try s.on_screen("settings_hit_detail");
    try testing.expect(s.shows("Increase effort after a failure") and s.shows("General"));
    try s.renderer.move_to(s.ctx, "settings_close");
    try s.settle();
    try testing.expect(!s.has("settings_hit_detail"));
}

test "settings window: an empty result list explains the miss and ignores Enter" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("nothing matches this text");
    try s.press(.down);
    try s.press(.enter);
    try testing.expect(s.has("settings_no_hits") and s.shows("No settings found"));
    try testing.expect(!s.has("settings_hit_selected") and !s.has("settings_anchor"));
    try testing.expectEqual(.none, s.app.take_intent());
}

test "settings window: undo a paste without changing the prompt draft" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("theme");
    const command: titan.event.Modifiers = if (@import("builtin").os.tag == .macos)
        .{ .super = true }
    else
        .{ .ctrl = true };
    try s.renderer.push(.{ .key = .{ .code = .codepoint, .codepoint = 'a', .mods = command } });
    try s.settle();
    try s.renderer.paste("font");
    try s.settle();
    const field = try s.rect("settings_search");
    _ = try s.text_rect("font", field);
    try s.renderer.push(.{ .key = .{ .code = .codepoint, .codepoint = 'z', .mods = command } });
    try s.settle();
    _ = try s.text_rect("theme", field);
    try testing.expectEqualStrings("Keep my draft", s.app.composer.text());
    try s.press(.escape);
    try testing.expectEqual(0, s.app.settings_window.search_undo.undo_count());
}

test "settings window: Escape clears the query then releases focus before closing" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("theme");
    try s.press(.escape);
    try testing.expect(!s.has("settings_hits"));
    try testing.expectEqual(s.ctx.find_tag("settings_search_input").?, s.ctx.focus);
    try s.press(.escape);
    try testing.expectEqual(s.ctx.find_tag("settings_window"), s.ctx.focus);
    try testing.expect(s.has("settings_window"));
    try s.press(.escape);
    try testing.expect(!s.has("settings_window") and s.has("side_settings"));
}

test "settings window: Close restores the workspace without changing its draft" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.query("theme");
    try s.click("settings_close");
    try testing.expect(s.has("sidebar") and !s.has("settings_header"));
    try testing.expectEqualStrings("Keep my draft", s.app.composer.text());
    try testing.expectEqual(.none, s.app.take_intent());
}

test "settings window: Escape closes an open select list before the page" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("appearance");
    try s.click("theme");
    try testing.expect(s.has("theme.list") and s.has("settings_search"));
    try s.press(.down);
    try s.press(.escape);
    try testing.expect(s.has("theme") and s.has("settings_window"));
    try testing.expect(!s.has("theme.list") and !s.has("palette_body"));
    try testing.expectEqual(.none, s.app.take_intent());
    try s.press(.escape);
    try testing.expect(!s.has("settings_window"));
}

test "settings window: gear writes at project scope and reopen reads the host value" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const client_file = @import("ymir_client");
    const link = @import("../../services/link.zig");
    const io = testing.io;
    var fixture: client_file.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var client: client_file.Client = try .init(gpa, io, .{
        .name = "settings-test",
        .timeout_ms = client_file.fixture.TIMEOUT_MS,
    });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const project: link.Project = .{ .id = hello.host.?.projects[0].id };
    const created = try client.call(arena, .@"session/create", .{ .project = project.id });
    const session = created.session.id;

    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    try link.load_sessions(&s.app, &client, arena, project);
    try link.open(&s.app, &client, arena, session);
    // This case checks the settings intents alone: skip the Diff load that the open asks for.
    s.app.diff_pending = false;
    try s.settle();
    try s.click("side_settings");
    try testing.expectEqual(.palette_load, s.app.intent);
    try link.perform(&s.app, &client, arena, project);
    for (0..200) |_| {
        _ = try link.read_connected(&s.app, &client, arena, project);
        if (s.app.palette.loaded and !s.app.palette_load.in_flight()) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(s.app.palette.loaded and !s.app.palette_load.in_flight());
    try s.settle();
    try s.nav("advanced");
    try s.click("grammar_offer");
    try testing.expectEqualStrings("ask", s.app.palette.filter());
    try s.renderer.write_text("-cancelled");
    try s.press(.escape);
    try testing.expectEqual(.none, s.app.take_intent());
    try testing.expect(s.has("grammar_offer") and s.shows("\"ask\""));
    try s.click("grammar_offer");
    for ("ask") |_| try s.renderer.press_key(.backspace, .{});
    try s.renderer.write_text("never");
    try s.press(.enter);
    try testing.expect(s.app.intent == .write_setting);
    try link.perform(&s.app, &client, arena, project);
    const params: client_file.wire.SettingsReadParams = .{
        .session = session,
        .keys = &.{"grammar_offer"},
    };
    const after = try client.call(arena, .@"settings/read", params);
    try testing.expectEqual(1, after.settings.len);
    try testing.expectEqualStrings("never", after.settings[0].value.string);
    try testing.expectEqual(.project, after.settings[0].scope.?);

    // Reload through the gear, with no cached palette. A local optimistic value cannot pass.
    try s.click("settings_close");
    try link.open(&s.app, &client, arena, session);
    try s.settle();
    try s.click("side_settings");
    try link.perform(&s.app, &client, arena, project);
    for (0..200) |_| {
        _ = try link.read_connected(&s.app, &client, arena, project);
        if (s.app.palette.loaded and !s.app.palette_load.in_flight()) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(s.app.palette.loaded and !s.app.palette_load.in_flight());
    try s.settle();
    try s.nav("advanced");
    try s.click("grammar_offer");
    try testing.expectEqualStrings("never", s.app.palette.filter());
    try s.renderer.write_text("-invalid");
    try s.press(.enter);
    try link.perform(&s.app, &client, arena, project);
    try testing.expectEqual(.failure, s.app.composer.notice_level);
    try testing.expect(s.app.composer.notice().len > 0);
    try s.settle();
    try testing.expect(s.has("grammar_offer") and s.shows("\"never\""));
    const refused = try client.call(arena, .@"settings/read", params);
    try testing.expectEqualStrings("never", refused.settings[0].value.string);
    try s.click("settings_close");
    try testing.expect(s.has("side_settings"));
    try testing.expect(s.app.composer.notice().len > 0);
}

// no reference test: git grep -n 'settings_row' a0301b53d -- 'src/*_test.odin' finds none.
test "settings window: page edits keep boolean number text model theme and choice write contracts" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "fake", .id = "backup", .name = "Backup", .context_window = 1000 },
        .{ .provider = "fake", .id = "primary", .name = "Primary", .context_window = 1000 },
    } }, &.{
        .{ .key = "auto_download", .type = .boolean, .scopes = &.{.project} },
        // A key that Settings does not know by name shows under Host settings.
        .{ .key = "retry_limit", .type = .integer, .scopes = &.{.global} },
        .{ .key = "fallback", .type = .string, .scopes = &.{.global} },
        .{ .key = "model", .type = .string, .scopes = &.{.session} },
        .{ .key = "theme", .type = .string, .scopes = &.{.project} },
        .{ .key = "mode", .type = .string, .scopes = &.{.session} },
    });
    try s.settle();
    try s.nav("advanced");
    try s.scroll_to("auto_download");
    try s.click("auto_download");
    const toggle = try s.take_write();
    try testing.expectEqual(.project, toggle.scope);
    try testing.expect(toggle.value.bool);
    // A model select lists "None" or "Last used" first, then the session's models.
    try s.nav("models");
    try s.click("fallback");
    try testing.expect(s.shows("\"Backup · fake\"") and s.shows("\"None\""));
    try s.press(.down);
    try s.press(.enter);
    const fallback = try s.take_write();
    try testing.expectEqualStrings("fallback", fallback.key);
    try testing.expectEqualStrings("fake/backup", fallback.value.string);
    try s.click("model");
    try testing.expect(s.shows("\"Last used\""));
    try s.press(.down);
    try s.press(.down);
    try s.press(.enter);
    try testing.expectEqualStrings("fake/primary", (try s.take_write()).value.string);
    try s.nav("appearance");
    try s.click("theme");
    try s.press(.down);
    try s.press(.enter);
    const theme = try s.take_write();
    try testing.expectEqualStrings("theme", theme.key);
    try testing.expectEqual(.global, theme.scope);
    try s.nav("security");
    try s.click("mode");
    try s.press(.down);
    try s.press(.enter);
    try testing.expectEqualStrings("ask", (try s.take_write()).value.string);
    try testing.expect(s.has("settings_window") and !s.has("palette_body"));
    // The search brings the row on screen below the Advanced page's own settings.
    try s.query("retry_limit");
    try s.press(.enter);
    try s.click("retry_limit");
    try s.renderer.type_char('0');
    try s.press(.enter);
    try testing.expect(s.has("palette_note"));
    try testing.expectEqual(.none, s.app.take_intent());
    try s.press(.backspace);
    try s.renderer.type_char('5');
    try s.press(.enter);
    const number = try s.take_write();
    try testing.expectEqual(.global, number.scope);
    try testing.expectEqual(5, number.value.integer);
}

// reference: src/gui/app_settings_nav.odin:436 (settings_confirm): Restore defaults first names
// the changed settings, "Restore the defaults of: %s?" (src/i18n/i18n.odin:2413), then Cancel or
// Restore.
test "settings window: Restore defaults asks first and lists the changed settings" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    try screen.click("reduce_motion");
    try testing.expect(screen.ctx.reduce_motion);
    const viewport = try screen.rect("settings_rows");
    for (0..NAV_WHEELS_MAX) |_| {
        if (viewport.contains((try screen.rect("spacing_more")).center())) break;
        try screen.renderer.push(.{ .wheel = .{
            .position = viewport.center(),
            .delta = .{ .x = 0, .y = 1 },
        } });
        try screen.settle();
    }
    try screen.click("spacing_more");
    try screen.click("settings_restore");
    try testing.expect(screen.ctx.reduce_motion);
    try testing.expect(screen.shows(
        "\"Restore the defaults of: Reduce motion, Code font size?\"",
    ));
    try testing.expect(!screen.has("settings_restore"));
    try screen.click("restore_cancel");
    try testing.expect(!screen.has("restore_ok"));
    try testing.expect(screen.ctx.reduce_motion);
    try testing.expectEqual(14, screen.app.code_font);
    // reference: src/gui/app_settings_nav.odin:436 (settings_confirm asks before it resets)
    try screen.click("settings_restore");
    try screen.click("restore_ok");
    try testing.expect(!screen.ctx.reduce_motion);
    try testing.expectEqual(13, screen.app.code_font);
    try testing.expect(!screen.has("restore_ok"));
}

// reference: src/gui/app_settings_nav.odin:436 (settings_confirm before Restore defaults).
test "settings window: Models lists the session's models; picks and resets write at once" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "zai", .id = "glm-5", .name = "GLM 5", .context_window = 1000 },
        .{ .provider = "openai-chatgpt", .id = "gpt-6", .name = "GPT 6", .context_window = 1000 },
    } }, &.{
        .{ .key = "model", .type = .string, .scopes = &.{ .session, .project, .global } },
        .{ .key = "fallback", .type = .string, .scopes = &.{.global} },
    });
    try s.settle();
    try s.nav("models");
    for ([_][]const u8{
        "\"Default model\"",                     "\"Last used\"",
        "\"Model for this project\"",            "\"The default model\"",
        "\"Reopen a session on its own model\"", "\"Fallback model\"",
        "\"None\"",
    }) |text| try testing.expect(s.shows(text));
    try testing.expect(!s.has("settings_reset") and !s.has("settings_empty"));
    // The default model: the list is the session's models, "NAME · provider".
    try s.click("model");
    try testing.expect(s.shows("\"GLM 5 · zai\"") and s.shows("\"GPT 6 · openai-chatgpt\""));
    try s.press(.down);
    try s.press(.enter);
    const default_model = try s.take_write();
    try testing.expectEqualStrings("model", default_model.key);
    try testing.expectEqualStrings("zai/glm-5", default_model.value.string);
    try testing.expectEqual(.global, default_model.scope);
    try testing.expect(!s.has("model.list"));
    // The project's model writes at the project's scope.
    try s.click("model_project");
    try s.press(.down);
    try s.press(.down);
    try s.press(.enter);
    const project_model = try s.take_write();
    try testing.expectEqualStrings("openai-chatgpt/gpt-6", project_model.value.string);
    try testing.expectEqual(.project, project_model.scope);
    // A value from the project's layer: its row shows it, with a reset that writes null there.
    s.app.palette.schema.take_layer("model", .{ .string = "zai/glm-5" }, .project);
    try s.settle();
    try testing.expect(s.shows("\"GLM 5 · zai\"") and s.shows("\"Last used\""));
    try s.click("settings_reset");
    const reset = try s.take_write();
    try testing.expectEqualStrings("model", reset.key);
    try testing.expect(reset.value == .null);
    try testing.expectEqual(.project, reset.scope);
    // Restore defaults resets the dirty rows of the page the same way, after its confirmation
    // (src/gui/app_settings_nav.odin:436).
    try s.click("settings_restore");
    try s.click("restore_ok");
    const restored = try s.take_write();
    try testing.expect(restored.value == .null);
    try testing.expectEqual(.project, restored.scope);
}

// reference: src/gui/app_settings_models.odin:19 (page_models: the no-list note at :27, the rows
// at :51-79, prices_settings at :80; the reopen toggle at :70);
// texts: src/i18n/i18n.odin:2051 and :2061-2091
test "settings models: reference titles, notes, reopen toggle, prices, and hidden tools mode" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 2400 }, 1);
    s.app.set_project_root("/work/demo");
    try s.app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "zai", .id = "glm-5", .name = "GLM 5", .context_window = 1000 },
    } }, &.{
        .{ .key = "model", .type = .string, .scopes = &.{ .session, .project, .global } },
        .{ .key = "fallback", .type = .string, .scopes = &.{.global} },
        .{ .key = "tools_mode", .type = .string, .scopes = &.{.global} },
        .{ .key = "tools_mode_models", .type = .object, .scopes = &.{.global} },
    });
    s.app.palette.model_tools.ready = true;
    try s.settle();
    try s.nav("models");
    try testing.expect(s.shows("\"Model for demo\""));
    for ([_][]const u8{
        "What a new session starts on. Last used: the model you picked last, in any session ",
        "This project's new sessions start on it, over the default model ",
        "On: a session goes on with the model picked in it. Off: every session opens on the " ++
            "default model ",
        "What a session runs when its model is not available here (its provider is not " ++
            "signed in, or the model is gone) ",
    }) |text| try testing.expect(try s.shows_wrapped(text));
    // Obsolete tools_mode and per-model codemode overrides stay hidden even when in the schema.
    try testing.expect(!s.has("tools_mode"));
    try testing.expect(!s.has("model_tools_mode"));
    try testing.expect(!s.has("model_tools_add"));
    try testing.expect(!s.shows("All tools"));
    try testing.expect(!s.shows("Codemode only"));
    try testing.expect(!s.shows("Tools for another model"));
    try testing.expect(!try s.shows_wrapped(
        "The lists are the models of the session on screen: open a session to fill them.",
    ));
    // The prices row comes after the fallback row.
    const frame: titan.metrics.Rect = .{ .x = 0, .y = 0, .width = 1400, .height = 2400 };
    const fallback = try s.text_rect("Fallback model", frame);
    const prices = try s.text_rect("Model prices", frame);
    try testing.expect(fallback.y < prices.y);
    try testing.expect(!s.app.client_settings.reopen_default);
    try s.click("model_reopen");
    try testing.expect(s.app.client_settings.reopen_default);
    try testing.expect(s.app.take_intent() != .write_setting);
    // With no models listed, the page says where the lists come from.
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{ .key = "model", .type = .string, .scopes = &.{ .session, .project, .global } },
    });
    try s.settle();
    try testing.expect(try s.shows_wrapped(
        "The lists are the models of the session on screen: open a session to fill them.",
    ));
}

// reference: src/gui/app_context_settings.odin:45 (the rows; their texts: src/i18n/i18n.odin:1953)
test "settings context: Summarize at and Keep show the reference titles and notes" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{ .key = "context", .type = .object, .scopes = &.{.global} },
    });
    try s.settle();
    try s.nav("context");
    for ([_][]const u8{ "\"Context summary\"", "\"Summarize at\"", "\"Keep\"" }) |text| {
        try testing.expect(s.shows(text));
    }
    try testing.expect(try s.shows_wrapped("Context size where the model writes one summary of " ++
        "the older steps. The default is the model's window less 15% (at least 16K), capped at " ++
        "180K; a set value may go up to that window limit. Agents and subagents read it at their " ++
        "next request"));
    try testing.expect(try s.shows_wrapped("Tokens of the newest steps that stay as they are " ++
        "after a summary (default: 15K). Agents and subagents read it at their next request"));
}

// reference: src/gui/app_settings.odin:533 (page_security: the mode row and its description;
// the sandbox rows at :539, :544 and :549, the last two only with the sandbox on); texts:
// src/i18n/i18n.odin:1819-1826 (mode labels and descriptions), :1862-1880 (sandbox rows)
test "settings security: reference titles, notes and labels; sandbox off hides network and bash" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 2400 }, 1);
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{
            .key = "mode",
            .type = .string,
            .scopes = &.{ .session, .project, .global },
            .default = .{ .string = "auto" },
        },
        .{
            .key = "sandbox",
            .type = .string,
            .scopes = &.{ .session, .project, .global },
            .default = .{ .string = "on" },
        },
        .{
            .key = "sandbox_net",
            .type = .string,
            .scopes = &.{ .session, .project, .global },
            .default = .{ .string = "on" },
        },
        .{
            .key = "sandbox_bash",
            .type = .string,
            .scopes = &.{ .session, .project, .global },
            .default = .{ .string = "all" },
        },
    });
    try s.settle();
    try s.nav("security");
    for ([_][]const u8{
        "\"Read-only\"", "\"Ask\"", "\"Auto\"", "\"Full access\"",
    }) |text| try testing.expect(s.shows(text));
    try testing.expect(try s.shows_wrapped(
        "Edit the project freely; ask for risky commands and paths outside it",
    ));
    // Generic schema rows for sandbox stay hidden; decoupled Access controls render instead.
    try testing.expect(!s.has("sandbox"));
    try testing.expect(!s.has("sandbox_net"));
    try testing.expect(!s.has("sandbox_bash"));
    try testing.expect(s.has("access_policy_enabled"));
    try testing.expect(s.has("access_sandbox_enabled"));
    s.app.palette.schema.take_layer("mode", .{ .string = "full" }, .global);
    try s.settle();
    try testing.expect(try s.shows_wrapped("No questions, except the hard locks"));
}

// reference: src/gui/app_settings.odin:400-418 (page_general: Start at) and
// src/gui/app_search.odin:129 (Search with); texts: src/i18n/i18n.odin:2036-2037 (srch_tool)
test "settings general: no Agent row; obsolete codemode rows stay hidden while search stays" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 2400 }, 1);
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{
            .key = "codemode_preferred",
            .type = .boolean,
            .scopes = &.{.global},
            .default = .{ .bool = true },
        },
        .{
            .key = "codemode_stream",
            .type = .string,
            .scopes = &.{.global},
            .default = .{ .string = "on" },
        },
        .{
            .key = "search",
            .type = .string,
            .scopes = &.{.global},
            .default = .{ .string = "fff" },
        },
    });
    try s.settle();
    try testing.expect(!s.has("driver"));
    try testing.expect(!s.has("codemode_preferred"));
    try testing.expect(!s.has("codemode_stream"));
    try testing.expect(!s.shows("Prefer codemode"));
    try testing.expect(!s.shows("Streamed codemode"));
    const rows_box = try s.rect("settings_rows");
    for (s.ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.modal.z() or cmd.kind != .text) continue;
        if (!rows_box.contains(cmd.box.center())) continue;
        const span = cmd.kind.text.text;
        const bytes = s.ctx.text.items[span.start..][0..span.len];
        try testing.expect(!std.mem.eql(u8, bytes, "Agent"));
    }
    for ([_][]const u8{
        "\"Start at\"",
        "\"Search with\"",
    }) |text| try testing.expect(s.shows(text));
    try testing.expect(try s.shows_wrapped("The working folder of a session opened on a " ++
        "folder: the launch folder (or the DIR given), or its git root. The project root " ++
        "(.ymir, AGENTS.md, settings) is the git root either way. Applies the next time ymir " ++
        "starts"));
    try testing.expect(try s.shows_wrapped("What ymir's agent greps and finds with first. When " ++
        "it cannot run here, the next one answers (fff, then ripgrep, then ymir's built-in " ++
        "search, which always runs). Each gives the same results. Applies to sessions started " ++
        "from now on"));
}

test "settings window: the rich block toggle changes only the client preference" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    try testing.expect(screen.shows("Rich blocks in chat"));
    try testing.expect(screen.app.view.chat_rich_blocks);
    try screen.click("chat_rich_blocks");
    try testing.expect(!screen.app.view.chat_rich_blocks);
    try testing.expect(screen.app.chat_rich_blocks_changed);
    try testing.expectEqual(.none, screen.app.take_intent());
    try screen.click("chat_rich_blocks");
    try testing.expect(screen.app.view.chat_rich_blocks);
}

test "settings window: Reduce motion changes the live context without a host write" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    try testing.expect(!screen.ctx.reduce_motion);
    const rows = try screen.rect("settings_rows");
    const title = try screen.text_rect("Reduce motion", rows);
    try screen.renderer.click(.{ .x = 813, .y = title.center().y });
    try screen.settle();
    try testing.expect(screen.ctx.reduce_motion);
    try testing.expect(screen.app.reduce_motion_changed);
    try testing.expectEqual(.none, screen.app.take_intent());
    try screen.click("settings_close");
    try testing.expect(screen.ctx.reduce_motion);
    try screen.click("side_settings");
    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    // reference: src/gui/app_settings_nav.odin:436 (settings_confirm asks before it resets)
    try screen.click("settings_restore");
    try screen.click("restore_ok");
    try testing.expect(!screen.ctx.reduce_motion);
}

test "app settings window: Shadows is on by default and does not send a host write" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    try testing.expect(screen.shows("Shadows"));
    try testing.expect(screen.app.shadows);
    try screen.click("shadows");
    try testing.expect(!screen.app.shadows);
    try testing.expectEqual(.none, screen.app.take_intent());
    // reference: src/gui/app_settings_nav.odin:436 (settings_confirm asks before it resets)
    try screen.click("settings_restore");
    try screen.click("restore_ok");
    try testing.expect(screen.app.shadows);
}

// reference: src/gui/app_fonts.odin:39,49 (font family rows precede spacing)
test "GUI spacing: edit the scale and individual sizes, then restore defaults" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1100 }, 1);
    screen.app.settings_window.open_page(.appearance);
    try screen.settle();
    try screen.scroll_to("spacing_scale");
    const slider = try screen.rect("spacing_scale");
    try screen.renderer.click(.{ .x = slider.x + 1, .y = slider.center().y });
    try screen.settle();
    try testing.expectEqual(25, screen.app.spacing.scale);
    try testing.expect(screen.shows("25%"));
    try screen.scroll_to("settings_reset");
    try screen.click("settings_reset");
    try testing.expectEqual(100, screen.app.spacing.scale);
    try screen.scroll_to("spacing_more");
    try screen.click("spacing_more");
    try testing.expectEqual(14, screen.app.code_font);
    const value = try screen.scroll_to_text("8 px");
    const code_button = try screen.rect("spacing_more");
    try screen.renderer.click(.{ .x = code_button.center().x, .y = value.center().y });
    try screen.settle();
    try testing.expectEqual(9, screen.app.spacing.message);
    try testing.expectEqual(8, screen.app.spacing.run);
    // reference: src/gui/app_settings_nav.odin:436 (settings_confirm asks before it resets)
    try screen.click("settings_restore");
    try screen.click("restore_ok");
    try testing.expectEqual(@as(@TypeOf(screen.app.spacing), .{}), screen.app.spacing);
    try testing.expectEqual(13, screen.app.code_font);
    try testing.expectEqual(.none, screen.app.take_intent());
}

// reference: src/gui/app_fonts.odin:43 and :53 (set_row with set_ui_font_note,
// set_code_font_note); EN strings src/i18n/i18n.odin:2447-2448.
test "settings fonts: the size rows explain what they change" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    s.app.settings_window.open_page(.appearance);
    try s.settle();
    const ui_note = "Text size in the sidebar, the chat and the menus, " ++
        "in points. Interface size scales everything at once";
    const code_note = "Text size of code blocks, diffs and file views, in points";
    const rows = try s.rect("settings_rows");
    for (0..NAV_WHEELS_MAX) |_| {
        if (try s.shows_wrapped(ui_note)) break;
        try s.renderer.push(.{ .wheel = .{
            .position = rows.center(),
            .delta = .{ .x = 0, .y = 1 },
        } });
        try s.settle();
    }
    try testing.expect(try s.shows_wrapped(ui_note));
    for (0..NAV_WHEELS_MAX) |_| {
        if (try s.shows_wrapped(code_note)) break;
        try s.renderer.push(.{ .wheel = .{
            .position = rows.center(),
            .delta = .{ .x = 0, .y = 1 },
        } });
        try s.settle();
    }
    try testing.expect(try s.shows_wrapped(code_note));
}

test "settings status bar: visual customizer presets, zones, and advanced template" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1400 }, 1);
    s.app.settings_window.open_page(.status_bar);
    try s.settle();
    try testing.expect(s.has("sfmt_preview_stage"));
    try testing.expect(s.has("sfmt_preview_composer"));
    try testing.expect(s.has("sfmt_zone_left"));
    try testing.expect(s.has("sfmt_zone_center"));
    try testing.expect(s.has("sfmt_zone_right"));
    try testing.expect(s.has("sfmt_palette"));
    try testing.expect(!s.has("settings_status_format"));

    // Preset pill updates format bidirectionally
    try s.click("sfmt_preset_compact");
    try testing.expectEqualStrings(
        "{ctx%} · {cost} {fill} {more} {fill} {usage:5h}",
        s.app.status_format.value(),
    );

    // Expand collapsible Advanced · Format Template
    try s.click("sfmt_adv_toggle");
    try testing.expect(s.has("settings_status_format"));
    try testing.expect(s.shows("\"Fields\""));
    try testing.expect(try s.shows_wrapped("Empty = inherit: a project's format wins over a " ++
        "model's, which wins over the default."));
}

test "settings scoped: Global -> Project -> Session switcher and appearance theme presets" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1000 }, 1);
    s.app.settings_window.open_page(.general);
    try s.settle();
    try testing.expect(s.has("settings_scope_bar"));
    try testing.expect(s.has("set_utility_surface"));

    try s.click("settings_scope_project");
    try testing.expectEqual(.project, s.app.settings_window.scope);
    try testing.expect(s.has("settings_project_scope_card"));

    try s.click("settings_scope_session");
    try testing.expectEqual(.session, s.app.settings_window.scope);
    try testing.expect(s.has("settings_session_overrides_card"));

    try s.click("settings_scope_global");
    try testing.expectEqual(.global, s.app.settings_window.scope);

    s.app.settings_window.open_page(.appearance);
    try s.settle();
    try testing.expect(s.has("theme_preset_grid"));
    try s.click("theme_preset_nord");
    try testing.expectEqual(.nord, s.app.window_themes.selected.get(.interface).preset);
}

test "settings scoped: project reset, scoped writes, and utility_surface restore" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1000 }, 1);
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{
            .key = "auto_download",
            .type = .boolean,
            .scopes = &.{ .global, .project, .session },
            .default = .{ .bool = false },
        },
        .{
            .key = "mode",
            .type = .string,
            .scopes = &.{ .global, .project, .session },
            .default = .{ .string = "default" },
        },
    });
    s.app.palette.schema.take_layer("mode", .{ .string = "plan" }, .project);
    s.app.settings_window.open_page(.general);
    try s.settle();

    // 1. utility_surface is tracked by LocalDiffs and restored by General Restore defaults
    s.app.client_settings.utility_surface = .tab;
    try s.settle();
    try s.click("settings_restore");
    try testing.expect(s.has("settings_confirm"));
    try testing.expect(s.shows("Settings, Usage & Profiler surface"));
    try s.click("restore_ok");
    try testing.expectEqual(.modal, s.app.client_settings.utility_surface);

    // 2. Project Scope banner resets cross-page project-layer overrides on a clean page
    try s.click("settings_scope_project");
    try testing.expect(s.has("settings_scope_reset"));
    try s.click("settings_scope_reset");
    // Must stay open on the next frame (never wiped by page-dirty check)
    try s.settle();
    try testing.expect(s.has("settings_project_confirm"));
    try testing.expect(s.has("project_reset_ok"));
    try s.click("project_reset_ok");
    const proj_reset = try s.take_write();
    try testing.expectEqualStrings("mode", proj_reset.key);
    try testing.expectEqual(.project, proj_reset.scope);
    try testing.expect(proj_reset.value == .null);

    // 3. Writes route through the active window.scope when allowed by the schema
    try s.nav("advanced");
    try s.settle();
    try s.scroll_to("auto_download");
    try s.click("auto_download");
    const proj_toggle = try s.take_write();
    try testing.expectEqualStrings("auto_download", proj_toggle.key);
    try testing.expectEqual(.project, proj_toggle.scope);
    try testing.expect(proj_toggle.value.bool);

    // 4. Session overrides card inspects entry.layer == .session with 1-click reset
    s.app.palette.schema.take_layer("mode", .{ .string = "plan" }, .project);
    try s.click("settings_scope_session");
    try testing.expect(!s.has("settings_session_reset_mode"));
    s.app.palette.schema.take_layer("mode", .{ .string = "ask" }, .session);
    try s.settle();
    try testing.expect(s.has("settings_session_reset_mode"));
    try s.scroll_to("settings_session_reset_mode");
    try s.click("settings_session_reset_mode");
    const sess_reset = try s.take_write();
    try testing.expectEqualStrings("mode", sess_reset.key);
    try testing.expectEqual(.session, sess_reset.scope);
    try testing.expect(sess_reset.value == .null);
}

test "settings scoped: default scopes restore while open and number/text edits use active scope" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1000 }, 1);
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{
            .key = "auto_download",
            .type = .boolean,
            .scopes = &.{ .global, .project, .session },
            .default = .{ .bool = false },
        },
        .{
            .key = "max_steps",
            .type = .integer,
            .scopes = &.{ .global, .project, .session },
            .default = .{ .integer = 10 },
        },
        .{
            .key = "custom_note",
            .type = .string,
            .scopes = &.{ .global, .project, .session },
            .default = .{ .string = "hi" },
        },
    });
    s.app.settings_window.open_page(.advanced);
    try s.settle();

    // Pop Settings into a Center Tab and select Project scope
    try s.click("settings_pop_out");
    try testing.expect(s.app.settings_window.popped);
    try s.click("settings_scope_project");

    // 1. Toggle writes with .project; next frame restores default_scope while Settings stays open
    const toggle_idx = s.app.palette.schema.find("auto_download").?;
    const toggle_default = s.app.palette.schema.entries[toggle_idx].default_scope;
    try testing.expectEqual(.session, toggle_default);
    try s.scroll_to("auto_download");
    try s.click("auto_download");
    const toggle_write = try s.take_write();
    try testing.expectEqualStrings("auto_download", toggle_write.key);
    try testing.expectEqual(.project, toggle_write.scope);

    // Next frame with Settings still open/popped restores default_scope (no palette/composer leak)
    try s.settle();
    try testing.expectEqual(toggle_default, s.app.palette.schema.entries[toggle_idx].scope);
    const external_write = s.app.palette.write_of(.{
        .toggle = .{ .entry = toggle_idx, .on = false },
    }).?;
    try testing.expectEqual(toggle_default, external_write.scope);

    // 2. Number row (.number) edits route through the active Project scope via palette.edit_field
    const num_idx = s.app.palette.schema.find("max_steps").?;
    const num_default = s.app.palette.schema.entries[num_idx].default_scope;
    try s.scroll_to("max_steps");
    try s.click("max_steps");
    try testing.expect(s.app.palette.shown);
    try testing.expectEqual(.project, s.app.palette.schema.entries[num_idx].scope);
    try s.settle();
    // Scope stays .project while the field editor popup is open
    try testing.expectEqual(.project, s.app.palette.schema.entries[num_idx].scope);
    s.app.palette.filter_len = 0;
    try s.renderer.write_text("42");
    try s.settle();
    try s.renderer.press_key(.enter, .{});
    _ = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    const num_write = try s.take_write();
    try testing.expectEqualStrings("max_steps", num_write.key);
    try testing.expectEqual(@as(i64, 42), num_write.value.integer);
    try testing.expectEqual(.project, num_write.scope);
    // After the editor closes, default scope is restored on the next frame
    try s.settle();
    try testing.expect(!s.app.palette.shown);
    try testing.expectEqual(num_default, s.app.palette.schema.entries[num_idx].scope);

    // 3. Text row (.text) edits route through the active Global scope via palette.edit_field
    try s.click("settings_scope_global");
    const text_idx = s.app.palette.schema.find("custom_note").?;
    const text_default = s.app.palette.schema.entries[text_idx].default_scope;
    try s.scroll_to("custom_note");
    try s.click("custom_note");
    try testing.expect(s.app.palette.shown);
    try testing.expectEqual(.global, s.app.palette.schema.entries[text_idx].scope);
    s.app.palette.filter_len = 0;
    try s.renderer.write_text("global-val");
    try s.settle();
    try s.renderer.press_key(.enter, .{});
    _ = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    const text_write = try s.take_write();
    try testing.expectEqualStrings("custom_note", text_write.key);
    try testing.expectEqualStrings("global-val", text_write.value.string);
    try testing.expectEqual(.global, text_write.scope);
    try s.settle();
    try testing.expectEqual(text_default, s.app.palette.schema.entries[text_idx].scope);
}

// reference: src/gui/app_statusrow.odin:527-556 (settings_status_row), :584 (sfmt_inherit);
// texts: src/i18n/i18n.odin:2264-2271, :2275-2294 (sfmt_*)
test "settings status bar: the format note, fields list and inherit note" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1400 }, 1);
    s.app.status_format.adv_open = true;
    s.app.settings_window.open_page(.status_bar);
    try s.settle();
    try testing.expect(try s.shows_wrapped("What the line above the composer shows. {field} " ++
        "shows a piece (click one above to insert it at the caret); {fill} takes the free " ++
        "width, so what follows goes right (several fills share it, {fill:2} takes twice as " ++
        "much; | is short for {fill}). A field with nothing to show disappears with one · " ++
        "next to it. \\| and \\{ write the characters themselves. Other text is shown as typed."));
    try testing.expect(s.shows("\"Fields\""));
    const fields = .{
        .{ "{ctx}", "context meter" },
        .{ "{status:key}", "one extension status item" },
        .{ "{error}", "build notes (else a banner; errors are toasts)" },
        .{ "{more}", "the … button: Skills, plugins" },
    };
    inline for (fields) |field| {
        try testing.expect(s.shows("\"" ++ field[0] ++ "\""));
        try testing.expect(s.shows("\"" ++ field[1] ++ "\""));
    }
    try testing.expect(try s.shows_wrapped("Empty = inherit: a project's format wins over a " ++
        "model's, which wins over the default."));
}

test "GUI status format: End and typing keep the field on one line" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    screen.renderer.frame_metrics = .pixels(.{ .width = 1000, .height = 1200 }, 1);
    screen.app.status_format.adv_open = true;
    screen.app.settings_window.open_page(.status_bar);
    try screen.settle();
    const field = try screen.rect("settings_status_format");
    const click_at: titan.metrics.Point = field.center();
    const prefix = @import("../../layouts/status/status_format.zig").DEFAULT;
    try testing.expect(screen.shows(prefix));
    try screen.renderer.click(click_at);
    try screen.settle();
    try screen.press(.end);
    try screen.renderer.write_text(" abc_END");
    try screen.settle();
    try testing.expectEqualStrings(prefix ++ " abc_END", screen.app.status_format.value());
    try testing.expectEqual(field.height, (try screen.rect("settings_status_format")).height);
    try testing.expect(screen.shows(prefix ++ " abc_END"));
    try testing.expectEqual(.none, screen.app.take_intent());
}

test "fff settings: the release buttons send only the command and render the host reply" {
    // no reference test: a0301b53d src/ and testdata/ lack this Settings session-note case.
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1400 }, 1);
    const fff = &s.app.settings_window.fff;
    // The gear opens Settings without writable rows until a main session is open.
    try s.click("side_settings");
    try testing.expect(s.has("settings_window"));
    try testing.expect(s.has("settings_session_note"));
    try testing.expect(!s.has("settings_row"));
    try s.click("settings_close");
    try testing.expect(!s.has("settings_window"));
    try testing.expectEqual(null, fff.take_command());
    try s.app.set_sessions(&.{.{ .id = "s_settings", .title = "Draft", .status = .idle }});
    try s.app.set_current("s_settings");
    try s.settle();
    try s.click("side_settings");
    try testing.expectEqual(.palette_load, s.app.take_intent());
    try s.query("Search with");
    try s.press(.enter);
    try testing.expectEqual(.status, fff.take_command());
    fff.accept(.{ .local = .{ .version = "0.11.0", .installed = false, .loads = false } });
    try s.settle();
    try testing.expect(s.shows("Version 0.11.0"));
    try testing.expect(s.shows("not found:"));
    try s.click("fff_check");
    try testing.expectEqual(.check, fff.take_command());
    try testing.expectEqual(.none, s.app.take_intent());
    fff.accept(.{ .busy = true });
    try s.settle();
    try testing.expect(s.shows("Checking…"));
    fff.accept(.{ .latest = "nightly", .nightly = true, .notice = .checked });
    try s.settle();
    try testing.expect(s.shows("fff nightly is available"));
    try testing.expect(s.shows("fff publishes only nightly builds now"));
    try s.click("fff_install");
    try testing.expectEqual(.install, fff.take_command());
    fff.accept(.{
        .local = .{ .version = "nightly", .installed = true, .loads = true },
        .latest = "nightly",
        .notice = .changed,
    });
    try s.settle();
    try testing.expect(s.shows("Version nightly"));
    try testing.expect(s.shows("installed from GitHub"));
    try testing.expect(!s.has("fff_install"));
    try s.click("fff_previous");
    try testing.expectEqual(.previous, fff.take_command());
}

test "settings window: a click on a segment writes the setting" {
    // Narrow: the jump scrolls the page to the row.
    for ([_]titan.Metrics{ WIDE, NARROW }) |metrics| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        s.renderer.frame_metrics = metrics;
        s.app.palette.schema.take("search", .{ .string = "fff" });
        try s.settle();
        try s.query("Search with");
        try s.press(.enter);
        try s.on_screen("search");
        // The last option, at the right end of the frame.
        const frame = try s.rect("search");

        // The control starts on a whole pixel: Levi leaves no fraction of its compression.
        try testing.expectEqual(@floor(frame.x), frame.x);
        try s.renderer.click(.{ .x = frame.x + frame.width - 8, .y = frame.y + frame.height / 2 });
        try s.settle();
        const write = try s.take_write();
        try testing.expectEqualStrings("search", write.key);
        try testing.expectEqualStrings("builtin", write.value.string);
    }
}

// reference: testdata/headless/wave1_text_btns.txt:1
test "Settings text controls: duplicate the selected profile and stack narrow choices" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1000 }, 1);
    s.app.settings_window.open_page(.subagents);
    try s.settle();
    try s.renderer.push(.{ .wheel = .{
        .position = (try s.rect("settings_rows")).center(),
        .delta = .{ .x = 0, .y = 20 },
    } });
    try s.settle();
    try s.click("subagent_profile_1");
    try s.click("subagent_profile_duplicate");
    const profiles = &s.app.subagent_profiles;
    const items = profiles.config.profiles.items;
    try testing.expectEqual(5, items.len);
    try testing.expectEqual(4, @backingInt(profiles.selected));
    try testing.expectEqualStrings("Save Claude 2", items[4].name);
    try testing.expectEqualDeep(items[1].routes, items[4].routes);
    try testing.expect(profiles.changed);
    s.renderer.frame_metrics = .pixels(.{ .width = 560, .height = 1000 }, 1);
    try s.settle();
    const first = try s.rect("subagent_profile_0");
    const second = try s.rect("subagent_profile_1");
    try testing.expectEqual(first.x, second.x);
    try testing.expect(first.y + first.height <= second.y);
}

fn expect_button_insets(
    screen: *Screen,
    tag: []const u8,
    text: []const u8,
    inset: f32,
) !void {
    const frame = &screen.renderer.frame_metrics;
    const box = try screen.rect(tag);
    const label = try screen.text_rect(text, box);
    const measured = screen.renderer.measure_text(.ui, text);
    const width = frame.text_width(measured.width);
    const density = frame.density;
    const epsilon = 0.01;
    try testing.expectApproxEqAbs(width + 2 * inset, box.width, epsilon);
    try testing.expectApproxEqAbs(inset * density, (label.x - box.x) * density, epsilon);
    const right = (box.x + box.width) - (label.x + label.width);
    try testing.expectApproxEqAbs(inset * density, right * density, epsilon);
    const id = screen.ctx.find_tag(tag) orelse return error.TagNotFound;
    const hit = screen.ctx.target_of(id) orelse return error.TagNotFound;
    try testing.expectEqual(box, hit.box);
    for (screen.ctx.commands.items) |command| {
        if (command.kind != .rectangle or command.data == .none) continue;
        const data = screen.ctx.data.items[@backingInt(command.data)];
        if (data.id != id) continue;
        try testing.expectEqual(hit.box, command.box);
        return;
    }
    return error.ButtonFillNotDrawn;
}

// reference: testdata/headless/wave1_text_btns.txt:1
test "Settings text controls: button widths and painted side insets at both densities" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    for ([_]f32{ 1, 2 }) |density| {
        const wide = titan.Metrics.pixels(.{ .width = 1400, .height = 1000 }, 1);
        screen.renderer.frame_metrics = wide.with_density(density);
        screen.app.settings_window.open_page(.storage);
        try screen.settle();
        try screen.renderer.move_to(screen.ctx, "storage_refresh");
        try screen.settle();
        try expect_button_insets(&screen, "storage_refresh", "Refresh sizes", 12);
        screen.app.settings_window.open_page(.subagents);
        try screen.settle();
        try screen.scroll_to("subagent_profile_duplicate");
        try expect_button_insets(&screen, "subagent_profile_duplicate", "Duplicate", 12);
        const narrow = titan.Metrics.pixels(.{ .width = 560, .height = 1000 }, 1);
        screen.renderer.frame_metrics = narrow.with_density(density);
        try screen.settle();
        try screen.scroll_to("subagent_profile_1");
        try screen.renderer.move_to(screen.ctx, "subagent_profile_1");
        try screen.settle();
        try expect_button_insets(&screen, "subagent_profile_1", "Save Claude", 10);
        try screen.scroll_to("subagent_profile_3");
        try screen.renderer.move_to(screen.ctx, "subagent_profile_3");
        try screen.settle();
        try expect_button_insets(&screen, "subagent_profile_3", "Fast", 10);
    }
}

// reference: src/gui/app_storage.odin:125 ("None" for a missing folder), :132 (Refresh sizes)
test "Settings text controls: Storage requests new sizes when Refresh sizes fires" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.settings_window.open_page(.storage);
    try s.settle();
    try testing.expect(s.app.storage_page.state == .requested);
    s.app.storage_page.state = .{ .ready = .{
        .state = .{ .bytes = 0 },
        .pastes = .missing,
    } };
    try s.settle();
    try testing.expect(s.shows("\"None\""));
    try s.click("storage_refresh");
    try testing.expect(s.app.storage_page.state == .requested);
    try testing.expect(s.shows("Measuring"));
}

test "settings storage: Remove on a worktree asks first and Escape keeps it" {
    const StoragePage = @import("StoragePage.zig");
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const page = &s.app.storage_page;
    s.app.settings_window.open_page(.storage);
    page.state = .{ .ready = .{ .state = .{ .bytes = 0 }, .pastes = .missing } };
    page.set_worktrees(&.{
        .init("run_1", "/tmp/w1", "w1", 1024, false, true, 0, false),
    });
    try s.settle();
    var runs: [StoragePage.WORKTREES_MAX][]const u8 = undefined;
    try s.click("wt_rm_0");
    try testing.expectEqual(0, page.take_cleanup_runs(&runs).len);
    try s.press(.escape);
    try testing.expect(!s.has("storage_confirm") and s.has("settings_window"));
    try testing.expectEqual(0, page.take_cleanup_runs(&runs).len);
    try s.click("wt_rm_0");
    try s.click("storage_confirm_yes");
    const queued = page.take_cleanup_runs(&runs);
    try testing.expectEqual(1, queued.len);
    try testing.expectEqualStrings("run_1", queued[0]);
}

// reference: src/gui/app_storage.odin:105 (page_storage), sizes by src/gui/app_files.odin:233
// (size_text); EN strings src/i18n/i18n.odin:2382-2390.
test "settings storage: the page note, Sessions and Pasted texts with Show and Delete" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.settings_window.open_page(.storage);
    try s.settle();
    s.app.storage_page.state = .{ .ready = .{
        .state = .{ .bytes = 3 * 1024 * 1024 },
        .pastes = .{ .bytes = 1500 },
    } };
    try s.settle();
    for ([_][]const u8{
        "What ymir and its helpers keep on this Mac. Every session is kept whole, " ++
            "with its pictures and tool outputs.",
        "Sessions",
        "Your chats. ymir never deletes them; delete old ones in Finder.",
        "Pasted texts",
        "Long pastes saved as files for the agent to read. Delete keeps the last day's.",
        "3.0 MB",
        "2 KB",
        "Refresh sizes",
    }) |text| {
        errdefer std.debug.print("not shown: {s}\n", .{text});
        try testing.expect(try s.shows_wrapped(text));
    }
    try s.click("storage_show_sessions");
    try testing.expectEqual(.sessions, s.app.storage_page.take_show().?);
    try s.click("storage_delete");
    try testing.expect(!s.app.storage_page.take_drop());
    try s.click("storage_confirm_yes");
    try testing.expect(s.app.storage_page.take_drop());
    s.app.storage_page.state = .{ .ready = .{ .state = .{ .bytes = 0 }, .pastes = .missing } };
    try s.settle();
    try testing.expect(s.shows("\"None\""));
    try testing.expect(!s.has("storage_delete") and !s.has("storage_show_pastes"));
    try testing.expect(s.has("storage_show_sessions"));
}

// reference: src/gui/app_settings_nav.odin:464 (settings_keyboard), :490 (keycap); EN strings
// src/i18n/i18n.odin:2422-2437 and the act_* rows it names.
test "settings keyboard: every shortcut by group, keys in keycaps" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1600 }, 1);
    s.app.settings_window.open_page(.keyboard);
    try s.settle();
    for ([_][]const u8{
        "General",                          "Go to session",
        "⌘K",
        "Open folder…",
        "⌘O",
        "Settings",
        "⌘,",
        "Toggle left panel",
        "⌘B",
        "Toggle right panel",
        "⌘D",
        "Expand / restore the right panel",
        "⇧Esc",
        "Cycle chat width",
        "⌘\\",
        "Find in the chat",
        "⌘F",
        "Reload ymir",
        "⌘R",
        "Rebuild & reload",
        "⌘⇧R",
        "Sessions & tabs",                  "New session",
        "⌘⇧N",
        "Side chat (/btw)",
        "⌘N",
        "Reopen the last side chat",
        "⌘⇧T",
        "Close tab",
        "⌘W",
        "Jump to session 1–9",
        "⌘1 … ⌘9",
        "Previous session",
        "⌘⇧[",
        "Next session",
        "⌘⇧]",
        "Next / previous tab",
        "⌃⇥  ⌃⇧⇥",
        "Composer",                         "Send (queues while working)",
        "↩",
        "Steer while working",
        "⌘↩",
        "New line",
        "⇧↩",
        "Earlier prompts",
        "↑  ↓",
        "Dictate (hold to talk)",
        "⌘⇧D",
        "Close a menu, cancel an edit",     "Esc",
    }) |text| {
        errdefer std.debug.print("not shown: {s}\n", .{text});
        try testing.expect(try s.scroll_to_wrapped(text));
    }
    try testing.expect(s.has("settings_keycap"));
    try testing.expect(!s.has("settings_empty"));
}

// reference: src/platform/keys_test.odin:7 (test_key_text): the keys off macOS.
test "settings keyboard: key text off macOS" {
    const keyboard = @import("settings_keyboard.zig");
    var buffer: [keyboard.KEY_TEXT_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Ctrl+Shift+N", keyboard.key_text_other(&buffer, "⌘⇧N"));
    try testing.expectEqualStrings(
        "Undo (Ctrl+Z)",
        keyboard.key_text_other(&buffer, "Undo (⌘Z)"),
    );
    try testing.expectEqualStrings(
        "Queue · Ctrl+click steers",
        keyboard.key_text_other(&buffer, "Queue · ⌘ click steers"),
    );
    try testing.expectEqualStrings(
        "Ctrl+Tab  Ctrl+Shift+Tab",
        keyboard.key_text_other(&buffer, "⌃⇥  ⌃⇧⇥"),
    );
    try testing.expectEqualStrings("Ctrl+Enter", keyboard.key_text_other(&buffer, "⌘↩"));
    try testing.expectEqualStrings("plain", keyboard.key_text_other(&buffer, "plain"));
}

test "settings nav: caret stays in search and disappears on every page button" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1400 }, 1);
    try s.settle();
    try s.click("settings_search_input");
    const field = try s.rect("settings_search_input");
    const caret = (s.ctx.extras.caret orelse return error.MissingSearchCaret).box;
    try testing.expect(caret.x >= field.x and caret.y >= field.y);
    try testing.expect(caret.x + caret.width <= field.x + field.width);
    try testing.expect(caret.y + caret.height <= field.y + field.height);

    try s.nav("about");
    try testing.expectEqual(null, s.app.settings_window.schema_page);
    try testing.expectEqual(null, s.ctx.extras.caret);
    for (std.enums.values(@import("settings_index.zig").Page)) |page| {
        try s.nav(@tagName(page));
        try testing.expectEqual(page, s.app.settings_window.schema_page);
        try testing.expectEqual(null, s.ctx.extras.caret);
    }
}

// reference: src/gui/app_sidebar_detail.odin:85-86 (THEME.add is the add ink, THEME.del the
// remove ink): the role dots take the ink tokens, not the diff fills.
test "settings subagents: reviewer and planner dots use ink tokens, not diff fills" {
    const SubagentProfiles = @import("SubagentProfiles.zig");
    try testing.expectEqual(
        titan.command.ColorToken.danger,
        SubagentProfiles.role_color(.reviewer),
    );
    try testing.expectEqual(
        titan.command.ColorToken.success,
        SubagentProfiles.role_color(.planner),
    );
}

// reference: src/gui/app_settings_subagents.odin:61 (role_color, model_short, pill_name,
// quota/cleanup labels, cell_bounds, collect_providers, account_anchor, curve_points).
test "settings subagents: role color, model_short, pill_name, labels, map providers, and curves" {
    const SubagentProfiles = @import("SubagentProfiles.zig");
    const subagents_model = @import("../../state/subagents.zig");

    // role_color and role_name: distinct tokens and user-visible names per role
    try testing.expectEqual(titan.command.ColorToken.accent, SubagentProfiles.role_color(.main));
    try testing.expectEqual(
        titan.command.ColorToken.success,
        SubagentProfiles.role_color(.subagent),
    );
    try testing.expectEqualStrings("Subagent", SubagentProfiles.role_name(.subagent));
    try testing.expectEqual(titan.command.ColorToken.warning, SubagentProfiles.role_color(.scout));
    try testing.expectEqual(titan.command.ColorToken.danger, SubagentProfiles.role_color(.oracle));

    // model_short
    try testing.expectEqualStrings("Agent's default", SubagentProfiles.model_short(""));
    try testing.expectEqualStrings("gpt-6", SubagentProfiles.model_short("openai/gpt-6"));
    try testing.expectEqualStrings("bare-model", SubagentProfiles.model_short("bare-model"));

    // pill_name: exact 32 codepoints stays intact; 33 codepoints truncates at 31 + ellipsis
    var pill_buf: [SubagentProfiles.PILL_BYTES_MAX]u8 = undefined;
    const exact_32 = "12345678901234567890123456789012";
    try testing.expectEqualStrings(exact_32, SubagentProfiles.pill_name(&pill_buf, exact_32));
    const over_32 = "123456789012345678901234567890123";
    try testing.expectEqualStrings(
        "1234567890123456789012345678901\u{2026}",
        SubagentProfiles.pill_name(&pill_buf, over_32),
    );
    // Multi-byte UTF-8 codepoint boundary check: 33 two-byte characters ("é" x 33)
    var utf8_33: [66]u8 = undefined;
    var expected_31: [62 + 3]u8 = undefined;
    for (0..33) |idx| {
        @memcpy(utf8_33[idx * 2 ..][0..2], "é");
        if (idx < 31) @memcpy(expected_31[idx * 2 ..][0..2], "é");
    }
    @memcpy(expected_31[62..65], "\u{2026}");
    const shortened = SubagentProfiles.pill_name(&pill_buf, &utf8_33);
    try testing.expect(std.unicode.utf8ValidateSlice(shortened));
    try testing.expectEqualStrings(&expected_31, shortened);

    // quota_label and cleanup_label
    var qbuf: [16]u8 = undefined;
    try testing.expectEqualStrings("off", SubagentProfiles.quota_label(&qbuf, 0));
    try testing.expectEqualStrings("80 %", SubagentProfiles.quota_label(&qbuf, 80));
    var cbuf: [24]u8 = undefined;
    try testing.expectEqualStrings("never", SubagentProfiles.cleanup_label(&cbuf, -1));
    try testing.expectEqualStrings("right away", SubagentProfiles.cleanup_label(&cbuf, 0));
    try testing.expectEqualStrings("after 30 s", SubagentProfiles.cleanup_label(&cbuf, 30));

    // cell_bounds vertical inset
    const cell = SubagentProfiles.cell_bounds(10, 20, 100, 30, 1.0);
    try testing.expectApproxEqAbs(@as(f32, 10), cell.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 22), cell.y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 26), cell.height, 0.01);

    // collect_providers deduplicates providers across primary and fallback routes
    var profile: subagents_model.Profile = .{ .name = "Test", .routes = .initFill(.{}) };
    profile.routes.set(.main, .{ .model = "anthropic/claude-opus" });
    profile.routes.set(.subagent, .{
        .model = "openai/gpt-5",
        .fallback = "anthropic/claude-sonnet",
    });
    profile.routes.set(.scout, .{ .model = "openai/gpt-5-mini" });
    var prov_buf: [SubagentProfiles.PROVIDERS_MAX][]const u8 = undefined;
    const prov_count = SubagentProfiles.collect_providers(&profile, &prov_buf);
    const provs = prov_buf[0..prov_count];
    try testing.expect(prov_count >= 2);
    try testing.expectEqualStrings("anthropic", provs[0]);
    try testing.expectEqualStrings("openai", provs[1]);

    // account_anchor and curve_points
    const anchor = SubagentProfiles.account_anchor(provs, "openai", 300, 10, 34, 28);
    try testing.expectApproxEqAbs(@as(f32, 300), anchor.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 10 + 34 + 14), anchor.y, 0.01);
    const fallback_anchor = SubagentProfiles.account_anchor(provs, "missing", 300, 10, 34, 28);
    try testing.expectApproxEqAbs(@as(f32, 10 + 14), fallback_anchor.y, 0.01);

    var pts: [SubagentProfiles.CURVE_POINTS]titan.Canvas.Point = undefined;
    SubagentProfiles.curve_points(.{ .x = 0, .y = 0 }, .{ .x = 100, .y = 50 }, &pts);
    try testing.expectApproxEqAbs(@as(f32, 0), pts[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 100), pts[pts.len - 1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 50), pts[pts.len - 1].y, 0.01);
}

// reference: src/gui/app_settings_subagents.odin:100 (page_subagents, settings_subagents,
// rename, wk_field, wk_table_draw, settings_subagents_menu, wk_map_draw).
test "settings subagents: profiles, rename, delete, scopes, route picker, route map, and limits" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 2400 }, 1);
    s.app.settings_window.open_page(.subagents);
    try s.settle();

    // Sections, route table, route map, and limits render
    try testing.expect(s.shows("Subagent profiles"));
    try testing.expect(s.shows("Subagent limits"));
    try testing.expect(s.has("wk_table"));
    try testing.expect(s.has("wk_map"));
    try testing.expect(s.has("wk_scope_global"));
    try testing.expect(s.has("wk_scope_project"));
    try testing.expect(s.has("wk_scope_session"));
    // reference: src/gui/app_settings_subagents.odin:183-189 (wk_field with the scope notes,
    // src/i18n/i18n.odin:2453-2455)
    try testing.expect(s.shows("The profile every project uses unless one is picked for it"));
    try testing.expect(s.shows("Overrides All projects for this project only"));
    try testing.expect(s.shows("Overrides the project's profile for this session only"));
    try testing.expect(s.has("wk_max"));
    try testing.expect(s.has("wk_quota"));
    try testing.expect(s.has("wk_cleanup"));
    try testing.expect(s.has("wk_quit"));
    try testing.expect(s.has("wk_prewalk"));

    // Duplicate -> Rename inline -> Commit with Enter -> Delete with confirmation
    try s.scroll_to("subagent_profile_duplicate");
    try s.click("subagent_profile_duplicate");
    try testing.expectEqual(@as(usize, 5), s.app.subagent_profiles.config.profiles.items.len);
    try s.scroll_to("subagent_profile_rename");
    try s.click("subagent_profile_rename");
    try testing.expect(s.has("subagent_profile_name"));
    // The field selects the name when it opens; End keeps it and moves the caret behind it.
    try s.press(.end);
    try s.renderer.write_text(" Custom");
    try s.press(.enter);
    try testing.expect(!s.app.subagent_profiles.renaming);
    try testing.expect(std.mem.endsWith(
        u8,
        s.app.subagent_profiles.config.profiles.items[4].name,
        " Custom",
    ));
    // A press on Rename while the field is open saves the name and closes the field.
    try s.scroll_to("subagent_profile_rename");
    try s.click("subagent_profile_rename");
    try s.press(.end);
    try s.renderer.write_text("s");
    try s.settle();
    for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
        try s.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = action,
            .position = center: {
                const box = try s.rect("subagent_profile_rename");
                break :center .{ .x = box.x + box.width / 2, .y = box.y + box.height / 2 };
            },
        } });
        try s.settle();
    }
    try testing.expect(!s.app.subagent_profiles.renaming);
    try testing.expect(std.mem.endsWith(
        u8,
        s.app.subagent_profiles.config.profiles.items[4].name,
        " Customs",
    ));
    // The next click opens it again.
    try s.click("subagent_profile_rename");
    try testing.expect(s.app.subagent_profiles.renaming);
    try s.press(.escape);
    try testing.expect(!s.app.subagent_profiles.renaming);
    // Two-click delete confirmation
    try s.scroll_to("subagent_profile_delete");
    try s.click("subagent_profile_delete");
    try testing.expect(s.app.subagent_profiles.deleting);
    try s.click("subagent_profile_delete");
    try testing.expectEqual(@as(usize, 4), s.app.subagent_profiles.config.profiles.items.len);

    // Select profile 0, open route model menu, and pick "Agent's default" via Enter
    try s.scroll_to("subagent_profile_0");
    try s.click("subagent_profile_0");
    try s.scroll_to("wk_model_subagent");
    try s.click("wk_model_subagent");
    try testing.expect(s.has("wk_model_subagent.list"));
    try testing.expect(s.has("wk_model_subagent.filter"));
    try s.press(.up);
    try s.press(.enter);
    try testing.expectEqualStrings(
        "",
        s.app.subagent_profiles.config.profiles.items[0].routes.get(.subagent).model,
    );

    // Prewalk toggle updates app.prewalk
    try testing.expect(!s.app.prewalk);
    try s.scroll_to("wk_prewalk");
    try s.click("wk_prewalk");
    try testing.expect(s.app.prewalk);
}

// reference: src/gui/app_fonts.odin:35 (settings_fonts); :72 (font_field);
// :85 (font_field_draw); :117 (settings_fonts_menu).
test "settings fonts: family picker, filter, missing font warning, and reset" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1800 }, 1);
    const FontSettings = @import("FontSettings.zig");
    try s.app.fonts.set_catalog(gpa, &.{
        .{ .name = "Inter", .mono = false },
        .{ .name = "JetBrains Mono", .mono = true },
        .{ .name = "Fira Code", .mono = true },
    });
    s.app.settings_window.open_page(.appearance);
    try s.settle();

    try testing.expect(s.has("font_field_ui"));
    try testing.expect(s.has("font_field_code"));
    try testing.expect(s.shows("System (SF Pro)"));
    try testing.expect(s.shows("System (SF Mono)"));

    // Open code font picker: opening requests a fresh system catalog even after initial load,
    // and staying open does not re-request every frame.
    try s.scroll_to("font_field_code");
    try s.click("font_field_code");
    try testing.expect(s.has("font_field_code.list"));
    try testing.expect(s.has("font_field_code.filter"));
    try testing.expect(s.app.fonts.take_catalog_request());
    try s.settle();
    try testing.expect(!s.app.fonts.take_catalog_request());
    try s.renderer.write_text("Jet");
    try s.settle();
    try testing.expect(s.shows("JetBrains Mono"));
    try s.press(.enter);
    try testing.expectEqualStrings("JetBrains Mono", s.app.fonts.family(.code));
    try testing.expect(!s.has("font_field_code.list"));

    // Reopening a picker after installing a new font requests a catalog reload and shows it.
    s.app.fonts.set_family(.ui, "Geist");
    try s.settle();
    try testing.expect(s.shows("Geist (not found)"));
    try s.scroll_to("font_field_ui");
    try s.click("font_field_ui");
    try testing.expect(s.app.fonts.take_catalog_request());
    try s.app.fonts.set_catalog(gpa, &.{
        .{ .name = "Geist", .mono = false },
        .{ .name = "Inter", .mono = false },
        .{ .name = "JetBrains Mono", .mono = true },
    });
    try s.settle();
    try testing.expect(s.app.fonts.found(.ui));
    try testing.expect(s.shows("Geist"));
    try s.press(.escape);

    // Missing font warning appears when the chosen family is not found
    s.app.fonts.set_family(.ui, "MissingFont");
    s.app.fonts.set_found(.ui, false);
    try s.settle();
    try testing.expect(s.shows("MissingFont (not found)"));

    // Reset all clears both families back to empty (system default)
    s.app.fonts.reset_all();
    try s.settle();
    try testing.expectEqualStrings("", s.app.fonts.family(.ui));
    try testing.expectEqualStrings("", s.app.fonts.family(.code));
    _ = FontSettings;
}

// reference: src/gui/app_sandbox.odin:58 (sandbox_view_read); :85 (sandbox_command);
// :99 (sandbox_view_layers); :150 (layer_name); :163 (sandbox_rows).
test "settings sandbox: layers, shared narrowing, command parse, summary, and grants" {
    const SandboxView = @import("SandboxView.zig");
    const wire = @import("ymir_client").wire;

    // layer_name covers every layer
    try testing.expectEqualStrings("the default", SandboxView.layer_name(.default));
    try testing.expectEqualStrings("the global setting", SandboxView.layer_name(.global));
    try testing.expectEqualStrings(
        "the project's shared file",
        SandboxView.layer_name(.project_shared),
    );
    try testing.expectEqualStrings("the project", SandboxView.layer_name(.project));
    try testing.expectEqualStrings("the session", SandboxView.layer_name(.session));

    // parse_command
    const Cmd = SandboxView.CommandResult;
    try testing.expectEqual(Cmd.not_command, SandboxView.parse_command("hello"));
    try testing.expectEqual(Cmd.invalid, SandboxView.parse_command("/ymir-sandbox"));
    try testing.expectEqual(Cmd.invalid, SandboxView.parse_command("/ymir-sandbox maybe"));
    try testing.expectEqual(Cmd{ .set = .on }, SandboxView.parse_command(" /ymir-sandbox on "));
    try testing.expectEqual(Cmd{ .set = .off }, SandboxView.parse_command("/ymir-sandbox off"));

    // Default-OFF effective resolution for both policy_enabled and sandbox.
    var view: SandboxView = .{};
    defer view.deinit(gpa);
    const eff_default = view.combine_layers();
    try testing.expectEqual(SandboxView.PolicySwitch.off, eff_default.policy_enabled);
    try testing.expectEqual(SandboxView.Layer.default, eff_default.policy_enabled_from);
    try testing.expectEqual(SandboxView.PolicyDefault.ask, eff_default.policy_default);
    try testing.expectEqual(SandboxView.SandboxMode.off, eff_default.sandbox);
    try testing.expectEqual(SandboxView.Layer.default, eff_default.sandbox_from);
    try testing.expectEqual(SandboxView.SandboxLevel.standard, eff_default.sandbox_level);
    try testing.expectEqual(SandboxView.NetPolicy.allowlist, eff_default.net);
    try testing.expectEqual(SandboxView.BashPolicy.all, eff_default.bash);
    var banner_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "Effective: Policy OFF · OS Sandbox OFF (fast default)",
        SandboxView.format_effective_banner(eff_default, &banner_buf),
    );

    // Shared project layer can narrow (global off -> shared on; global net on -> shared localhost;
    // global level standard -> shared guarded; global default ask -> shared deny)
    // but cannot widen (global bash ask -> shared all).
    view.take_setting(gpa, .{
        .key = "sandbox",
        .chain = &.{
            .{ .scope = .global, .value = .{ .string = "off" } },
            .{ .scope = .project_shared, .value = .{ .string = "on" } },
        },
    });
    view.take_setting(gpa, .{
        .key = "sandbox_level",
        .chain = &.{
            .{ .scope = .global, .value = .{ .string = "standard" } },
            .{ .scope = .project_shared, .value = .{ .string = "guarded" } },
        },
    });
    view.take_setting(gpa, .{
        .key = "sandbox_net",
        .chain = &.{
            .{ .scope = .global, .value = .{ .string = "on" } },
            .{ .scope = .project_shared, .value = .{ .string = "localhost" } },
        },
    });
    view.take_setting(gpa, .{
        .key = "sandbox_bash",
        .chain = &.{
            .{ .scope = .global, .value = .{ .string = "ask" } },
            .{ .scope = .project_shared, .value = .{ .string = "all" } },
        },
    });
    view.take_setting(gpa, .{
        .key = "policy_default",
        .chain = &.{
            .{ .scope = .global, .value = .{ .string = "ask" } },
            .{ .scope = .project_shared, .value = .{ .string = "deny" } },
        },
    });
    const eff1 = view.combine_layers();
    try testing.expectEqual(SandboxView.PolicySwitch.off, eff1.policy_enabled);
    try testing.expectEqual(SandboxView.PolicyDefault.deny, eff1.policy_default);
    try testing.expectEqual(SandboxView.Layer.project_shared, eff1.policy_default_from);
    try testing.expectEqual(SandboxView.SandboxMode.on, eff1.sandbox);
    try testing.expectEqual(SandboxView.Layer.project_shared, eff1.sandbox_from);
    try testing.expectEqual(SandboxView.SandboxLevel.guarded, eff1.sandbox_level);
    try testing.expectEqual(SandboxView.Layer.project_shared, eff1.sandbox_level_from);
    try testing.expectEqual(SandboxView.NetPolicy.localhost, eff1.net);
    try testing.expectEqual(SandboxView.Layer.project_shared, eff1.net_from);
    try testing.expectEqual(SandboxView.BashPolicy.ask, eff1.bash);
    try testing.expectEqual(SandboxView.Layer.global, eff1.bash_from);

    // Independent toggle combinations across Global, Project, and Session scopes.
    // Case A: policy=on (global), sandbox=off (session override).
    view.apply_write(.global, .policy_enabled, .{ .policy_enabled = .on });
    view.apply_write(.session, .sandbox, .{ .sandbox = .off });
    view.apply_write(.session, .sandbox_bash, .{ .bash = .read });
    const eff2 = view.combine_layers();
    try testing.expectEqual(SandboxView.PolicySwitch.on, eff2.policy_enabled);
    try testing.expectEqual(SandboxView.Layer.global, eff2.policy_enabled_from);
    try testing.expectEqual(SandboxView.SandboxMode.off, eff2.sandbox);
    try testing.expectEqual(SandboxView.Layer.session, eff2.sandbox_from);
    try testing.expectEqual(SandboxView.BashPolicy.read, eff2.bash);
    try testing.expectEqual(SandboxView.Layer.session, eff2.bash_from);

    // Case B: policy=off (project override), sandbox=on (project override).
    view.apply_write(.project, .policy_enabled, .{ .policy_enabled = .off });
    view.apply_write(.session, .sandbox, .inherit);
    view.apply_write(.project, .sandbox, .{ .sandbox = .on });
    const eff3 = view.combine_layers();
    try testing.expectEqual(SandboxView.PolicySwitch.off, eff3.policy_enabled);
    try testing.expectEqual(SandboxView.Layer.project, eff3.policy_enabled_from);
    try testing.expectEqual(SandboxView.SandboxMode.on, eff3.sandbox);
    try testing.expectEqual(SandboxView.Layer.project, eff3.sandbox_from);

    // Case C: both on (session policy=on + project sandbox=on).
    view.apply_write(.session, .policy_enabled, .{ .policy_enabled = .on });
    const eff4 = view.combine_layers();
    try testing.expectEqual(SandboxView.PolicySwitch.on, eff4.policy_enabled);
    try testing.expectEqual(SandboxView.Layer.session, eff4.policy_enabled_from);
    try testing.expectEqual(SandboxView.SandboxMode.on, eff4.sandbox);
    try testing.expectEqual(SandboxView.Layer.project, eff4.sandbox_from);

    // Security page renders decoupled Policy + OS Sandbox controls cleanly.
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1800 }, 1);
    s.app.settings_window.open_page(.security);
    try s.settle();
    try testing.expect(s.has("access_effective_banner"));
    try testing.expect(s.has("access_scope_selector"));
    try testing.expect(s.has("access_policy_enabled"));
    try testing.expect(s.has("access_policy_default"));
    try testing.expect(s.has("access_sandbox_enabled"));
    try testing.expect(s.has("access_sandbox_level"));
    try testing.expect(s.has("access_sandbox_net"));
    try testing.expect(s.has("access_sandbox_bash"));
    try testing.expect(s.has("access_net_allow_input"));
    // Switching to Session scope hides net_allow editor and shows scope note (forbids session).
    s.app.sandbox_view.selected_scope = .session;
    try s.settle();
    try testing.expect(!s.has("access_net_allow_input"));
    try testing.expect(s.has("access_net_allow_scope_note"));
    _ = wire;
}

test "settings access: deny_caps toggles, policy_grants revoke, and policy_log viewer" {
    const SandboxView = @import("SandboxView.zig");
    const wire = @import("ymir_client").wire;

    var view: SandboxView = .{};
    defer view.deinit(gpa);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. deny_caps loads from `policy` JSON and round-trips preserving rules.
    const pol_json =
        \\{"deny_caps":["http","git"],"rules":[{"match":"exec:ls","decision":"allow"}]}
    ;
    const pol_val = try std.json.parseFromSliceLeaky(wire.Value, arena, pol_json, .{});
    view.take_setting(gpa, .{
        .key = "policy",
        .chain = &.{
            .{ .scope = .project, .value = pol_val },
        },
    });
    const proj_caps = view.policy_scopes.getPtrConst(.project).deny_caps;
    try testing.expect(proj_caps.contains(.http));
    try testing.expect(proj_caps.contains(.git));
    try testing.expect(!proj_caps.contains(.shell));

    try testing.expect(view.apply_deny_cap(.project, .shell, true));
    try testing.expect(view.apply_deny_cap(.project, .http, false));
    const built = try view.build_policy_value(arena, .project);
    try testing.expect(built == .object);
    const caps_arr = built.object.get("deny_caps").?.array.items;
    try testing.expectEqual(@as(usize, 2), caps_arr.len);
    try testing.expectEqualStrings("shell", caps_arr[0].string);
    try testing.expectEqualStrings("git", caps_arr[1].string);
    try testing.expect(built.object.get("rules") != null);

    // 2. policy_grants loads per project and session scope.
    const grants_val = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        "[\"exec git push origin\"]",
        .{},
    );
    view.take_setting(gpa, .{
        .key = "policy_grants",
        .chain = &.{
            .{ .scope = .session, .value = grants_val },
        },
    });
    try testing.expectEqual(@as(u8, 1), view.policy_grants.getPtrConst(.session).count);
    try testing.expectEqualStrings(
        "exec git push origin",
        view.policy_grants.getPtrConst(.session).slice()[0].slice(),
    );

    // 3. session/policy_log populates bounded entries and renders cleanly on Security page.
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 2400 }, 1);
    s.app.sandbox_view.take_setting(gpa, .{
        .key = "policy_grants",
        .chain = &.{.{ .scope = .session, .value = grants_val }},
    });
    s.app.sandbox_view.take_policy_log(.{
        .events = &.{
            .{
                .call_id = "call_1",
                .tool = "codemode",
                .action = "exec rm -rf /tmp/x",
                .decision = .deny,
                .rule = "deny_caps shell",
                .layer = "project",
            },
        },
    });
    s.app.settings_window.open_page(.security);
    try s.settle();
    for (std.enums.values(SandboxView.Capability)) |cap| {
        try testing.expect(s.has(cap.tag_name()));
    }
    try testing.expect(s.has("policy_grant_2_0"));
    try testing.expect(s.has("access_policy_log_section"));
    try testing.expect(s.has("access_policy_log_refresh"));
    // A failed read offers Retry, and its press asks for the log again.
    _ = s.app.take_intent();
    s.app.sandbox_view.take_policy_log_error("The host did not answer");
    try s.settle();
    try s.scroll_to("access_policy_log_error");
    try testing.expect(s.has("access_policy_log_retry"));
    try s.click("access_policy_log_retry");
    const retried = s.app.take_intent();
    try testing.expect(retried.write_setting.sandbox == .refresh_policy_log);
}
test "settings access: policy simple rules preserve raw rules and net_allow respects scopes" {
    const SandboxView = @import("SandboxView.zig");
    const wire = @import("ymir_client").wire;

    var view: SandboxView = .{};
    defer view.deinit(gpa);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Load an existing project policy containing raw `rules` + an `allow_dirs` entry.
    const existing_json =
        \\{"rules":[{"match":"exec:git status","decision":"allow","why":"ok"}],"allow_dirs":["src"]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(wire.Value, arena, existing_json, .{});
    view.take_setting(gpa, .{
        .key = "policy",
        .chain = &.{
            .{ .scope = .project, .value = parsed },
        },
    });
    const proj_policy = view.policy_scopes.getPtrConst(.project);
    try testing.expect(proj_policy.has_raw_rules);
    try testing.expectEqual(@as(usize, 1), proj_policy.items_of(.allow_dirs).len);
    try testing.expectEqualStrings("src", proj_policy.items_of(.allow_dirs)[0]);

    // Add entries across all 6 simple rule lists.
    try testing.expect(try view.apply_policy_add(gpa, .project, .allow_dirs, "docs"));
    try testing.expect(try view.apply_policy_add(gpa, .project, .deny_dirs, "/etc/shadow"));
    try testing.expect(try view.apply_policy_add(gpa, .project, .allow_cmds, "zig build"));
    try testing.expect(try view.apply_policy_add(gpa, .project, .deny_cmds, "rm -rf"));
    try testing.expect(try view.apply_policy_add(gpa, .project, .allow_net, "api.github.com"));
    try testing.expect(try view.apply_policy_add(gpa, .project, .deny_net, "evil.example.com"));

    // Removing one entry preserves the others and the raw `rules` array.
    try testing.expect(view.apply_policy_remove(gpa, .project, .allow_dirs, 0));
    const built = try view.build_policy_value(arena, .project);
    try testing.expect(built == .object);
    const obj = built.object;
    // Raw `rules` preserved!
    const raw_rules = obj.get("rules").?;
    try testing.expect(raw_rules == .array);
    try testing.expectEqual(@as(usize, 1), raw_rules.array.items.len);
    try testing.expectEqualStrings(
        "exec:git status",
        raw_rules.array.items[0].object.get("match").?.string,
    );
    // All 6 simple rule lists match expected contents.
    try testing.expectEqual(@as(usize, 1), obj.get("allow_dirs").?.array.items.len);
    try testing.expectEqualStrings("docs", obj.get("allow_dirs").?.array.items[0].string);
    try testing.expectEqualStrings("/etc/shadow", obj.get("deny_dirs").?.array.items[0].string);
    try testing.expectEqualStrings("zig build", obj.get("allow_cmds").?.array.items[0].string);
    try testing.expectEqualStrings("rm -rf", obj.get("deny_cmds").?.array.items[0].string);
    try testing.expectEqualStrings("api.github.com", obj.get("allow_net").?.array.items[0].string);
    try testing.expectEqualStrings(
        "evil.example.com",
        obj.get("deny_net").?.array.items[0].string,
    );

    // net_allow works on global and project, and is refused on session.
    try testing.expect(SandboxView.TargetScope.global.allows_net_allow());
    try testing.expect(SandboxView.TargetScope.project.allows_net_allow());
    try testing.expect(!SandboxView.TargetScope.session.allows_net_allow());
    try testing.expect(!try view.apply_net_allow_add(gpa, .session, "example.com"));

    try testing.expect(try view.apply_net_allow_add(gpa, .global, "api.openai.com"));
    try testing.expect(try view.apply_net_allow_add(gpa, .global, "*.github.com:443"));
    const na_val = try view.build_net_allow_value(arena, .global);
    try testing.expect(na_val == .array);
    try testing.expectEqual(@as(usize, 2), na_val.array.items.len);
    try testing.expectEqualStrings("api.openai.com", na_val.array.items[0].string);
    try testing.expectEqualStrings("*.github.com:443", na_val.array.items[1].string);

    try testing.expect(view.apply_net_allow_remove(gpa, .global, 0));
    const na_after = try view.build_net_allow_value(arena, .global);
    try testing.expectEqual(@as(usize, 1), na_after.array.items.len);
    try testing.expectEqualStrings("*.github.com:443", na_after.array.items[0].string);
    try testing.expect(view.apply_net_allow_remove(gpa, .global, 0));
    try testing.expectEqual(wire.Value.null, try view.build_net_allow_value(arena, .global));
}

test "settings sandbox: project storage label, OOM propagation, and stale state clear" {
    const SandboxView = @import("SandboxView.zig");
    const wire = @import("ymir_client").wire;

    try testing.expectEqualStrings(
        ".ymir/local/settings.json",
        SandboxView.TargetScope.project.storage_label(),
    );

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // OOM while parsing extra_json must propagate instead of dropping raw `rules`.
    var view: SandboxView = .{};
    defer view.deinit(gpa);
    const raw_pol =
        \\{"rules":[{"match":"exec:git status","decision":"allow","why":"ok"}],"allow_dirs":["src"]}
    ;
    const parsed_pol = try std.json.parseFromSliceLeaky(wire.Value, arena, raw_pol, .{});
    const parsed_hosts = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        "[\"api.github.com\"]",
        .{},
    );
    view.take_setting(gpa, .{
        .key = "policy",
        .chain = &.{.{ .scope = .session, .value = parsed_pol }},
    });
    view.take_setting(gpa, .{
        .key = "net_allow",
        .chain = &.{.{ .scope = .project, .value = parsed_hosts }},
    });

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        view.build_policy_value(failing.allocator(), .session),
    );

    // Clearing settings before a full settings/read snapshot drops omitted policy/net_allow state.
    view.clear_settings(gpa);
    const cleared_dirs = view.policy_scopes.getPtrConst(.session).items_of(.allow_dirs);
    try testing.expectEqual(@as(usize, 0), cleared_dirs.len);
    try testing.expect(!view.policy_scopes.getPtrConst(.session).has_raw_rules);
    try testing.expectEqual(
        @as(usize, 0),
        view.net_allow_scopes.getPtrConst(.project).items.items.len,
    );

    // Switching to another session in App clears cached sandbox_view policy and net_allow entries.
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    try s.app.set_current("s1");
    s.app.take_setting(.{
        .key = "policy",
        .chain = &.{.{ .scope = .session, .value = parsed_pol }},
    });
    s.app.take_setting(.{
        .key = "net_allow",
        .chain = &.{.{ .scope = .project, .value = parsed_hosts }},
    });
    const sb = &s.app.sandbox_view;
    try testing.expectEqual(
        @as(usize, 1),
        sb.policy_scopes.getPtrConst(.session).items_of(.allow_dirs).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        sb.net_allow_scopes.getPtrConst(.project).items.items.len,
    );

    try s.app.set_current("s2");
    try testing.expectEqual(
        @as(usize, 0),
        sb.policy_scopes.getPtrConst(.session).items_of(.allow_dirs).len,
    );
    try testing.expectEqual(
        @as(usize, 0),
        sb.net_allow_scopes.getPtrConst(.project).items.items.len,
    );
}

// reference: src/gui/app_settings_checks.odin:14 (page_checks); :20 (page_checks.cmd);
// :21 (page_checks.flag).
test "settings code checks: checkers, formatters, missing note, toggles, errors" {
    const CodeChecks = @import("../../services/CodeChecks.zig");

    // join_cmd
    var cmd_buf: [CodeChecks.CMD_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "odin check {dir} -vet -no-entry-point",
        CodeChecks.join_cmd(&cmd_buf, &.{ "odin", "check", "{dir}", "-vet", "-no-entry-point" }),
    );

    // Layer merging: defaults -> user -> project (project wins); legacy servers key is ignored.
    var cc: CodeChecks = .{};
    defer cc.deinit();
    try cc.load_from_texts(
        gpa,
        "{\"checks\":[{\"id\":\"odin\",\"enabled\":false,\"format_on\":true}]," ++
            "\"servers\":[{\"id\":\"ols\",\"enabled\":false}]}",
        "{\"checks\":[{\"id\":\"odin\",\"enabled\":true}]}",
    );
    var odin_checker: ?CodeChecks.Checker = null;
    for (cc.checks) |ch| {
        if (std.mem.eql(u8, ch.id, "odin")) odin_checker = ch;
    }
    try testing.expect(odin_checker != null);
    try testing.expect(odin_checker.?.enabled);
    try testing.expect(odin_checker.?.format_on);
    try testing.expectEqual(@as(usize, 0), cc.servers.len);

    // Opens without requiring a main session and renders checkers and formatters only (no LSP).
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 2400 }, 1);
    s.app.settings_window.open_page(.code_checks);
    try s.settle();

    try testing.expect(s.has("checks_note"));
    try testing.expect(s.has("checks_head"));
    try testing.expect(!s.has("servers_head"));
    try testing.expect(s.shows("Checkers"));
    try testing.expect(!s.shows("Language servers"));
    try testing.expect(s.shows("odin check {dir} -vet -no-entry-point"));
    try testing.expect(s.shows("Format odin files"));
    try testing.expect(!s.shows("ols (lsp)"));

    // S7: switches stay disabled until checks.json finishes loading.
    try testing.expect(s.app.code_checks.loading);
    try s.scroll_to("ck_fmt_odin");
    try s.click("ck_fmt_odin");
    try testing.expect(s.app.code_checks.take_pending_toggle() == null);
    try s.app.code_checks.load_from_texts(gpa, null, null);
    try s.settle();
    try testing.expect(!s.app.code_checks.loading);

    // Mark a checker missing: the page names the missing program. A failed save is an error
    // toast (src/gui/app_settings_checks.odin:22), tested in ui/gui/checks_io.zig.
    for (s.app.code_checks.checks) |*ch| {
        if (std.mem.eql(u8, ch.id, "odin")) ch.found = false;
    }
    try s.settle();
    try s.scroll_to("ck_on_odin");
    try testing.expect(s.shows("not installed: odin"));
    try testing.expect(!s.has("checks_error"));

    // Toggling formatter queues a format_on edit
    try s.scroll_to("ck_fmt_odin");
    try s.click("ck_fmt_odin");
    const fmt_toggle = s.app.code_checks.take_pending_toggle();
    try testing.expect(fmt_toggle != null);
    try testing.expectEqual(CodeChecks.Kind.checks, fmt_toggle.?.kind);
    try testing.expectEqualStrings("odin", fmt_toggle.?.id());
    try testing.expectEqual(CodeChecks.FlagKey.format_on, fmt_toggle.?.key);
    try testing.expect(fmt_toggle.?.value);

    // Disabling checker queues enabled=false and hides its formatter row
    try s.click("ck_on_odin");
    const chk_toggle = s.app.code_checks.take_pending_toggle();
    try testing.expect(chk_toggle != null);
    try testing.expectEqual(CodeChecks.FlagKey.enabled, chk_toggle.?.key);
    try testing.expect(!chk_toggle.?.value);
    try testing.expect(!s.has("ck_fmt_odin"));
}

test "settings code checks: switches align and format rows sit below their checks" {
    const viewports = [_]titan.metrics.Size{
        .{ .width = 1280, .height = 800 },
        .{ .width = 560, .height = 600 },
    };
    const switches = [_][]const u8{
        "ck_on_go",
        "ck_on_rust",
        "ck_on_typescript",
        "ck_fmt_go",
    };
    const formatted = [_]struct { id: []const u8, fmt_title: []const u8 }{
        .{ .id = "odin", .fmt_title = "Format odin files" },
        .{ .id = "go", .fmt_title = "Format go files" },
        .{ .id = "rust", .fmt_title = "Format rust files" },
        .{ .id = "python", .fmt_title = "Format python files" },
    };
    for (viewports) |size| {
        for ([_]f32{ 1, 2 }) |density| {
            var s: Screen = undefined;
            try s.workspace();
            defer s.deinit();
            s.renderer.frame_metrics = titan.Metrics.pixels(size, 1).with_density(density);
            try s.app.code_checks.load_from_texts(gpa, null, null);
            s.app.settings_window.open_page(.code_checks);
            try s.settle();

            const first = try s.rect(switches[0]);
            const right = first.x + first.width;
            for (switches[1..]) |tag| {
                const box = try s.rect(tag);
                try testing.expectApproxEqAbs(right, box.x + box.width, 1.0 / density);
            }

            const modal = try s.rect("settings_window");
            const indent: f32 = @floatFromInt(s.renderer.frame_metrics.space(.xl));
            for (formatted) |item| {
                var row_buf: [32]u8 = undefined;
                var frow_buf: [32]u8 = undefined;
                var on_buf: [32]u8 = undefined;
                var fmt_buf: [32]u8 = undefined;
                const row_tag = std.mem.print(&row_buf, "ck_row_{s}", .{item.id}) catch unreachable;
                const frow_tag = std.mem.print(
                    &frow_buf,
                    "ck_fmt_row_{s}",
                    .{item.id},
                ) catch unreachable;
                const on_tag = std.mem.print(&on_buf, "ck_on_{s}", .{item.id}) catch unreachable;
                const fmt_tag = std.mem.print(&fmt_buf, "ck_fmt_{s}", .{item.id}) catch unreachable;
                const chk_row = try s.rect(row_tag);
                const fmt_row = try s.rect(frow_tag);
                try testing.expect(fmt_row.y >= chk_row.y + chk_row.height);
                try testing.expectApproxEqAbs(chk_row.x + indent, fmt_row.x, 1.0 / density);

                const on_box = try s.rect(on_tag);
                const fmt_box = try s.rect(fmt_tag);
                try testing.expect(fmt_box.y >= on_box.y + on_box.height);

                try s.scroll_to(fmt_tag);
                const fmt_title = try s.text_rect(item.fmt_title, modal);
                const chk_title = try s.text_rect(item.id, modal);
                try testing.expect(fmt_title.y >= chk_title.y + chk_title.height);
                try testing.expectApproxEqAbs(chk_title.x + indent, fmt_title.x, 1.0 / density);
            }
        }
    }
}

test "settings skills: group sub-skills render as indented child rows with aligned switches" {
    const InstallSkills = @import("../../layouts/overlays/InstallSkills.zig");
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    s.renderer.frame_metrics = titan.Metrics.pixels(.{ .width = 1280, .height = 800 }, 1);
    s.app.install_skills.available = true;
    const subs = try gpa.alloc([]u8, 2);
    subs[0] = try gpa.dupe(u8, "zig-lang");
    subs[1] = try gpa.dupe(u8, "ymir-ui");
    var srcs: std.ArrayList(InstallSkills.Source) = .empty;
    try srcs.append(gpa, .{
        .name = try gpa.dupe(u8, "ymir-pack"),
        .url = try gpa.dupe(u8, "/local/pack"),
        .path = try gpa.dupe(u8, ""),
        .branch = try gpa.dupe(u8, ""),
        .commit = try gpa.dupe(u8, ""),
        .from = try gpa.dupe(u8, ""),
        .group = true,
        .subs = subs,
    });
    s.app.install_skills.replace_srcs(gpa, srcs);
    s.app.settings_window.open_page(.skills);
    try s.settle();

    try s.click("skill_group_show");
    const modal = try s.rect("settings_window");
    const indent: f32 = @floatFromInt(s.renderer.frame_metrics.space(.xl));
    const grp_title = try s.text_rect("ymir-pack", modal);
    const sub_title = try s.text_rect("zig-lang", modal);
    try testing.expect(!s.shows("ymir-pack/zig-lang"));
    try testing.expectApproxEqAbs(grp_title.x + indent, sub_title.x, 1.0);
    const grp_sw = try s.rect("skill_group_on");
    const sub_sw = try s.rect("skill_sub_on");
    try testing.expectApproxEqAbs(grp_sw.x + grp_sw.width, sub_sw.x + sub_sw.width, 1.0);
    try testing.expect(sub_sw.y >= grp_sw.y + grp_sw.height);
}

// no reference test: git grep -n 'set_start_at' a0301b53d -- 'src/*_test.odin' finds none.
test "settings window: general controls appear above session note when no main session is open" {
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try s.click("side_settings");
    try testing.expect(s.has("settings_window"));
    const start_box = s.ctx.box_of(s.ctx.find_tag("set_start_at").?).?;
    const note_box = s.ctx.box_of(s.ctx.find_tag("settings_session_note").?).?;
    try testing.expect(start_box.y < note_box.y);
}

fn expect_settings_modal_over_subagent(s: *Screen) !void {
    const id = s.ctx.find_tag("settings_window") orelse return error.TagNotFound;
    var drawn_on_modal = false;
    for (s.ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.modal.z() or cmd.data == .none) continue;
        if (s.ctx.data.items[@backingInt(cmd.data)].id == id) {
            drawn_on_modal = true;
            break;
        }
    }
    try testing.expect(drawn_on_modal);
    const close_id = s.ctx.find_tag("settings_close") orelse return error.TagNotFound;
    var close_target = s.ctx.target_of(close_id) orelse return error.TargetNotFound;
    close_target.layer = .modal;
    try testing.expectEqual(.yes, s.ctx.match_point(close_target.box.center(), close_target));
    const bar_id = s.ctx.find_tag("subagent_bar") orelse return error.TagNotFound;
    const bar = s.ctx.target_of(bar_id) orelse return error.TargetNotFound;
    try testing.expectEqual(.occluded, s.ctx.match_point(bar.box.center(), bar));
    try testing.expect(s.has("settings_row") and !s.has("settings_session_note"));
}

test "settings window: subagent tab opens Settings from gear, shortcut and palette" {
    var s: Screen = undefined;
    try s.workspace();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "s_main", .title = "Main", .status = .idle }});
    try s.app.set_current("s_main");
    try s.app.subagents.update(.{ .session = "w_1", .state = "running", .name = "Subagent" });
    s.app.open_subagent(0);
    s.app.diff_pending = false;
    try s.settle();
    try testing.expectEqual(@as(?u32, 0), s.app.active_subagent_tab());
    try testing.expect(s.has("subagent_bar"));
    try testing.expectEqual(.subagent_read, s.app.take_intent());

    // 1. Gear button opens Settings on the modal layer and loads the schema.
    try s.click("side_settings");
    try testing.expect(s.has("settings_window"));
    try testing.expectEqual(.palette_load, s.app.take_intent());
    try s.app.palette.fill(gpa, .{}, .{}, &.{
        .{ .key = "search", .type = .string, .scopes = &.{.project} },
        .{ .key = "auto_download", .type = .boolean, .scopes = &.{.project} },
    });
    try s.settle();
    try expect_settings_modal_over_subagent(&s);
    try s.nav("advanced");
    try s.scroll_to("auto_download");
    try s.click("auto_download");
    const toggle = try s.take_write();
    try testing.expectEqualStrings("auto_download", toggle.key);
    try testing.expect(toggle.value.bool);
    try s.nav("appearance");
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);
    try s.click("settings_close");
    try testing.expect(!s.has("settings_window"));
    try testing.expectEqual(@as(?u32, 0), s.app.active_subagent_tab());
    try testing.expect(s.has("subagent_bar"));
    // 2. Shortcut (Cmd+, / Ctrl+,) opens Settings, takes clicks, and closes back to subagent tab.
    const mac = @import("builtin").os.tag == .macos;
    const command: titan.event.Modifiers = if (mac) .{ .super = true } else .{ .ctrl = true };
    const comma: titan.event.Key = .{ .code = .codepoint, .codepoint = ',', .mods = command };
    try s.renderer.push(.{ .key = comma });
    try s.settle();
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);
    try s.nav("general");
    try expect_settings_modal_over_subagent(&s);
    try s.renderer.push(.{ .key = comma });
    try s.settle();
    try testing.expect(!s.has("settings_window"));
    try testing.expectEqual(@as(?u32, 0), s.app.active_subagent_tab());
    try testing.expect(s.has("subagent_bar"));

    // 3. Command palette action opens Settings on the modal layer and closes back to subagent tab.
    const cmd_k: titan.event.Key = .{ .code = .codepoint, .codepoint = 'k', .mods = command };
    try s.renderer.push(.{ .key = cmd_k });
    try s.settle();
    try testing.expect(s.has("palette"));
    try s.renderer.write_text("Settings");
    try s.settle();
    try s.press(.enter);
    try expect_settings_modal_over_subagent(&s);
    try s.nav("subagents");
    try testing.expectEqual(.subagents, s.app.settings_window.schema_page);
    try s.press(.escape);
    try testing.expect(!s.has("settings_window"));
    try testing.expectEqual(@as(?u32, 0), s.app.active_subagent_tab());
    try testing.expect(s.has("subagent_bar"));
}

test "settings theme color editor: rows, live pick, save custom theme, and reset" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    try s.app.window_themes.start(gpa, testing.io, root);
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    s.app.settings_window.open_page(.appearance);
    try s.settle();

    // Collapsed by default so Appearance keeps its existing layout.
    try testing.expect(s.has("theme_customize"));
    try testing.expect(!s.has("theme_color_canvas"));
    const base_canvas = titan.themes.theme(.targino).rgba(.background);
    try testing.expectEqual(base_canvas, s.ctx.options.theme.rgba(.background));

    // Open the editor: rows draw for theme tokens with swatch and hex.
    try s.click("theme_customize");
    const rows = try s.rect("settings_rows");
    for (0..8) |_| {
        const box = try s.rect("theme_color_surface");
        if (box.y + box.height + 24 < rows.y + rows.height) break;
        try s.renderer.push(.{ .wheel = .{
            .position = rows.center(),
            .delta = .{ .x = 0, .y = 1 },
        } });
        try s.settle();
    }
    try testing.expect(s.has("theme_color_canvas"));
    try testing.expect(s.has("theme_color_surface"));
    try testing.expect(s.has("theme_color_text"));
    try testing.expect(s.has("theme_color_tool"));
    try testing.expect(s.shows("#121112"));

    // Click a token trigger: ColorPicker popover opens anchored to the row.
    const trigger_box = try s.rect("theme_color_canvas");
    try s.click("theme_color_canvas");
    try testing.expect(s.has("theme_color_popup_canvas"));
    const popup_box = try s.rect("theme_color_popup_canvas");
    try testing.expect(@abs(popup_box.x - trigger_box.x) <= popup_box.width);

    // Escape closes the open color picker popover without closing Settings.
    try s.press(.escape);
    try testing.expect(!s.has("theme_color_popup_canvas"));
    try testing.expect(s.has("settings_window"));
    try s.click("theme_color_canvas");
    try testing.expect(s.has("theme_color_popup_canvas"));

    // Pick a palette swatch: live token colour changes immediately.
    try s.click("theme_color_palette_canvas.0");
    try testing.expect(!s.has("theme_color_popup_canvas"));
    const picked_canvas = s.ctx.options.theme.rgba(.background);
    try testing.expect(!std.meta.eql(base_canvas, picked_canvas));

    // Reset restores the base theme live.
    try s.click("theme_editor_reset");
    try testing.expectEqual(base_canvas, s.ctx.options.theme.rgba(.background));

    // Pick again and Save writes the custom theme JSON through the existing WindowThemes path.
    try s.click("theme_color_canvas");
    try testing.expect(s.has("theme_color_popup_canvas"));
    try s.click("theme_color_palette_canvas.0");
    try testing.expectEqual(picked_canvas, s.ctx.options.theme.rgba(.background));
    try s.click("theme_editor_save");
    try testing.expectEqual(picked_canvas, s.ctx.options.theme.rgba(.background));
    try testing.expectEqual(@as(usize, 0), s.app.window_themes.diagnostics.items.len);
    try testing.expect(s.app.window_themes.selected.get(.interface) == .file);
    try testing.expectEqual(application.Intent.none, s.app.take_intent());

    var hex_buf: [9]u8 = undefined;
    const expected_hex = std.fmt.bufPrint(&hex_buf, "#{x:0>2}{x:0>2}{x:0>2}", .{
        picked_canvas.r, picked_canvas.g, picked_canvas.b,
    }) catch unreachable;
    const saved_bytes = try tmp.dir.readFileAlloc(
        testing.io,
        ".ymir/themes/custom.json",
        gpa,
        .limited(64 * 1024),
    );
    defer gpa.free(saved_bytes);
    try testing.expect(std.mem.find(u8, saved_bytes, expected_hex) != null);
    try testing.expect(std.mem.find(u8, saved_bytes, "\"version\":1") != null);

    // Edit surface via hex input and verify live apply + Restore defaults clears unsaved edits.
    const base_surface = titan.themes.theme(.targino).rgba(.surface);
    try s.click("theme_color_surface");
    try testing.expect(s.has("theme_color_popup_surface"));
    try s.click("theme_color_hex_surface");
    for (0..10) |_| try s.press(.backspace);
    try s.renderer.write_text("#334455");
    try s.settle();
    try s.press(.enter);
    const hex_surface: titan.command.Rgba = .{ .r = 0x33, .g = 0x44, .b = 0x55, .a = 255 };
    try testing.expectEqual(hex_surface, s.ctx.options.theme.rgba(.surface));
    try s.click("settings_restore");
    try s.click("restore_ok");
    try testing.expectEqual(base_canvas, s.ctx.options.theme.rgba(.background));
    try testing.expectEqual(base_surface, s.ctx.options.theme.rgba(.surface));
}

test "settings window: drag resizes, reopen keeps size, Default size resets, saved size clamps" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    const settings_mod = @import("settings_window.zig");
    const large_frame: titan.Metrics = .pixels(.{ .width = 1600, .height = 1000 }, 1);
    s.renderer.frame_metrics = large_frame;
    try s.settle();
    const initial = try s.rect("settings_window");
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_W, initial.width);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_H, initial.height);
    try testing.expect(!s.has("settings_default_size"));

    // Multi-frame drag of the corner handle by (+100, +50): modal grows and shows "Default size".
    const grip = try s.rect("dialog_resize");
    const start = grip.center();
    const mid: titan.event.Point = .{ .x = start.x + 50, .y = start.y + 25 };
    const end: titan.event.Point = .{ .x = start.x + 100, .y = start.y + 50 };
    try s.renderer.push(.{ .motion = .{ .position = start } });
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try s.settle();
    try testing.expect(s.ctx.capture != .none);
    try s.renderer.push(.{ .motion = .{ .button = .left, .position = mid } });
    try s.settle();
    try s.renderer.push(.{ .motion = .{ .button = .left, .position = end } });
    try s.settle();
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
    try s.settle();
    const grown = try s.rect("settings_window");
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_W + 100, grown.width);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_H + 50, grown.height);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_W + 100, s.app.client_settings.settings_w);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_H + 50, s.app.client_settings.settings_h);
    try testing.expect(s.has("settings_default_size"));

    // Close and reopen: resized dimensions persist.
    try s.click("settings_close");
    try testing.expect(!s.has("settings_window"));
    try s.click("side_settings");
    try testing.expect(s.has("settings_window"));
    const reopened = try s.rect("settings_window");
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_W + 100, reopened.width);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_H + 50, reopened.height);
    try testing.expect(s.has("settings_default_size"));

    // Press "Default size": restores 960 x 720, updates saved client settings, hides button.
    try s.click("settings_default_size");
    const reset_box = try s.rect("settings_window");
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_W, reset_box.width);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_H, reset_box.height);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_W, s.app.client_settings.settings_w);
    try testing.expectEqual(settings_mod.MODAL_DEFAULT_H, s.app.client_settings.settings_h);
    try testing.expect(!s.has("settings_default_size"));

    // A saved size larger than the frame is clamped to frame minus inset.
    const laptop: titan.Metrics = .pixels(.{ .width = 1280, .height = 800 }, 1);
    s.renderer.frame_metrics = laptop;
    s.app.client_settings.settings_w = 2000;
    s.app.client_settings.settings_h = 1500;
    try s.settle();
    const clamped = try s.rect("settings_window");
    const margin: f32 = @floatFromInt(laptop.space(settings_mod.modal_inset(&laptop)));
    try testing.expectEqual(laptop.size.width - 2 * margin, clamped.width);
    try testing.expectEqual(laptop.size.height - 2 * margin, clamped.height);
    try testing.expect(s.has("settings_default_size"));
}

test "settings window: K2 controls use kit Select, NumberInput, and Button with A11 and D3" {
    // 1. General: kit Select on set_start_at (s1 and s2, wide and narrow), A11 inset, Down opens.
    for ([_]struct { w: f32, h: f32, scale: f32 }{
        .{ .w = 1280, .h = 900, .scale = 1 },
        .{ .w = 1280, .h = 900, .scale = 2 },
        .{ .w = 560, .h = 600, .scale = 1 },
    }) |cfg| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        s.renderer.frame_metrics = .pixels(.{ .width = cfg.w, .height = cfg.h }, cfg.scale);
        s.app.settings_window.open_page(.general);
        try s.settle();

        try s.scroll_to("set_start_at");
        try s.click("set_start_at");
        try testing.expect(s.has("set_start_at.list"));
        try testing.expect(!s.has("settings_select_list"));
        const list = try s.rect("set_start_at.list");
        const row0 = try s.rect("set_start_at.0");
        const row1 = try s.rect("set_start_at.1");
        const inset = s.renderer.frame_metrics.gap(.menu_hover_inset);
        const gap = s.renderer.frame_metrics.gap(.menu_row_gap);
        try testing.expect(row0.x - list.x >= inset - 1);
        try testing.expect((list.x + list.width) - (row0.x + row0.width) >= inset - 1);
        try testing.expect(row1.y - (row0.y + row0.height) >= gap - 1);

        try s.press(.escape);
        try testing.expect(!s.has("set_start_at.list"));
        try testing.expect(s.has("settings_window"));
        try s.press(.down);
        try testing.expect(s.has("set_start_at.list"));
    }

    // 2. Security: kit NumberInput on full_delay with keyboard edit, step, and D3 right-edge align.
    for ([_]struct { w: f32, h: f32, scale: f32 }{
        .{ .w = 1280, .h = 900, .scale = 1 },
        .{ .w = 560, .h = 600, .scale = 1 },
    }) |cfg| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        s.renderer.frame_metrics = .pixels(.{ .width = cfg.w, .height = cfg.h }, cfg.scale);
        s.app.settings_window.open_page(.security);
        try s.settle();

        try s.scroll_to("full_delay");
        const delay_box = try s.rect("full_delay");
        const quiet_box = try s.rect("set_full_quiet");
        try testing.expectApproxEqAbs(
            quiet_box.x + quiet_box.width,
            delay_box.x + delay_box.width,
            1.0,
        );
        try testing.expect(s.has("full_delay.less"));
        try testing.expect(s.has("full_delay.field"));
        try testing.expect(s.has("full_delay.more"));
        try s.click("full_delay.more");
        try testing.expectEqual(@as(i32, 11), s.app.client_settings.full_access_highlight_s);
        try s.click("full_delay.field");
        try s.renderer.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'a',
            .mods = .{ .super = true },
        } });
        try s.renderer.write_text("42");
        try s.press(.enter);
        try testing.expectEqual(@as(i32, 42), s.app.client_settings.full_access_highlight_s);
        try s.press(.up);
        try testing.expectEqual(@as(i32, 43), s.app.client_settings.full_access_highlight_s);
        try s.press(.down);
        try testing.expectEqual(@as(i32, 42), s.app.client_settings.full_access_highlight_s);
    }

    // 3. Subagents: kit Select combobox + kit Select limits + D3 alignment + kit Button.
    for ([_]struct { w: f32, h: f32, scale: f32 }{
        .{ .w = 1280, .h = 900, .scale = 1 },
        .{ .w = 560, .h = 600, .scale = 1 },
    }) |cfg| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        s.renderer.frame_metrics = .pixels(.{ .width = cfg.w, .height = cfg.h }, cfg.scale);
        s.app.settings_window.open_page(.subagents);
        try s.settle();

        try s.scroll_to("wk_model_subagent");
        try s.click("wk_model_subagent");
        try testing.expect(s.has("wk_model_subagent.list"));
        try testing.expect(s.has("wk_model_subagent.filter"));
        try testing.expect(!s.has("wk_menu"));
        try s.press(.escape);
        try testing.expect(!s.has("wk_model_subagent.list"));
        try testing.expect(s.has("settings_window"));

        try s.scroll_to("wk_quota");
        const quota_box = try s.rect("wk_quota");
        try s.scroll_to("wk_cleanup");
        const cleanup_box = try s.rect("wk_cleanup");
        try s.scroll_to("wk_quit");
        const quit_box = try s.rect("wk_quit");
        try testing.expectApproxEqAbs(
            quota_box.x + quota_box.width,
            cleanup_box.x + cleanup_box.width,
            1.0,
        );
        try testing.expectApproxEqAbs(
            cleanup_box.x + cleanup_box.width,
            quit_box.x + quit_box.width,
            1.0,
        );
        try s.click("wk_quit");
        try testing.expect(s.has("wk_quit.list"));
        try s.press(.escape);
        try testing.expect(!s.has("wk_quit.list"));
    }

    // 4. Appearance: FontSettings combobox on kit Select.
    {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        s.renderer.frame_metrics = .pixels(.{ .width = 1280, .height = 900 }, 1);
        try s.app.fonts.set_catalog(gpa, &.{
            .{ .name = "Inter", .mono = false },
            .{ .name = "JetBrains Mono", .mono = true },
        });
        s.app.settings_window.open_page(.appearance);
        try s.settle();
        try s.scroll_to("font_field_code");
        try s.click("font_field_code");
        try testing.expect(s.has("font_field_code.list"));
        try testing.expect(s.has("font_field_code.filter"));
        try testing.expect(!s.has("font_menu"));
        try s.renderer.write_text("Jet");
        try s.settle();
        try s.press(.enter);
        try testing.expectEqualStrings("JetBrains Mono", s.app.fonts.family(.code));
    }
}

test "settings chat: word editing mode toggles granular vs standard and updates keyboard page" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1600 }, 1);
    try testing.expectEqual(.granular, s.app.client_settings.word_edit_mode);

    s.app.settings_window.open_page(.chat);
    try s.settle();
    try testing.expect(s.shows("Word editing"));
    try testing.expect(s.has("set_word_edit_mode"));
    try testing.expect(s.has("set_word_edit_mode.0"));
    try testing.expect(s.has("set_word_edit_mode.1"));

    // Switch to Standard (.default).
    try s.click("set_word_edit_mode.1");
    try testing.expectEqual(.default, s.app.client_settings.word_edit_mode);

    // Keyboard page reflects Standard word/line editing labels.
    s.app.settings_window.open_page(.keyboard);
    try s.settle();
    try testing.expect(try s.scroll_to_wrapped("Previous / next word"));
    try testing.expect(try s.scroll_to_wrapped("Delete word"));

    // Restore defaults on Chat resets Word editing back to Granular.
    s.app.settings_window.open_page(.chat);
    try s.settle();
    try s.click("settings_restore");
    try testing.expect(s.shows("\"Restore the defaults of: Word editing?\""));
    try s.click("restore_ok");
    try testing.expectEqual(.granular, s.app.client_settings.word_edit_mode);

    s.app.settings_window.open_page(.keyboard);
    try s.settle();
    try testing.expect(try s.scroll_to_wrapped("Previous / next sub-word"));
    try testing.expect(try s.scroll_to_wrapped("Delete sub-word"));

    // Close settings and verify composer applies the active word_edit_mode end to end.
    s.app.settings_window.shown = false;
    s.app.focus = .composer;
    s.app.composer.set_text("foo_bar");
    try s.settle();
    try s.renderer.press_key(.backspace, .{ .alt = true });
    try s.settle();
    try testing.expectEqualStrings("foo_", s.app.composer.text());
    try s.renderer.press_key(.backspace, .{ .super = true });
    try s.settle();
    try testing.expectEqualStrings("", s.app.composer.text());

    s.app.client_settings.word_edit_mode = .default;
    s.app.composer.set_text("foo_bar");
    try s.settle();
    try s.renderer.press_key(.backspace, .{ .alt = true });
    try s.settle();
    try testing.expectEqualStrings("", s.app.composer.text());

    s.app.composer.set_text("foo_bar");
    try s.settle();
    try s.renderer.press_key(.backspace, .{ .super = true });
    try s.settle();
    try testing.expectEqualStrings("", s.app.composer.text());
}

test "settings window: pops out to a tab, keeps its page, and docks back to the modal" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.nav("appearance");
    try s.click("settings_pop_out");
    try testing.expect(s.app.settings_window.popped);
    try testing.expect(s.has("page_tabs") and s.has("page_tab_body"));
    try testing.expect(s.has("settings_header") and !s.has("settings_close"));
    try testing.expect(!s.has("settings_window"));
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);

    // The chat comes back with its draft; the page waits behind its tab.
    try s.click("page_tab_chat");
    try testing.expect(s.has("page_tabs") and !s.has("page_tab_body"));
    try testing.expect(!s.has("settings_header"));
    try testing.expectEqualStrings("Keep my draft", s.app.composer.text());
    try s.click("page_tab_settings");
    try testing.expect(s.has("settings_header"));
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);

    try s.click("settings_pop_out");
    try testing.expect(!s.app.settings_window.popped);
    try testing.expect(s.has("settings_close") and !s.has("page_tabs"));
    try testing.expectEqual(.appearance, s.app.settings_window.schema_page);

    try s.click("settings_pop_out");
    try s.click("page_tab_close_settings");
    try testing.expect(!s.has("page_tabs") and !s.has("settings_header"));
}

test "page tabs: Usage and Profiler pop out side by side and Escape returns to the chat" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("settings_close");
    try s.click("side_usage");
    try s.click("usage_pop_out");
    try testing.expect(s.has("page_tab_usage") and !s.has("usage_close"));
    s.app.open_profiler(s.ctx);
    try s.settle();
    try s.click("profiler_pop_out");
    try testing.expect(s.has("page_tab_usage") and s.has("page_tab_profiler"));
    try testing.expect(s.app.profiler.open and !s.app.usage_page.shown);
    try s.click("page_tab_usage");
    try testing.expect(s.app.usage_page.shown and !s.app.profiler.open);
    try s.press(.escape);
    try testing.expect(!s.app.usage_page.shown and s.has("page_tab_usage"));
    try testing.expect(!s.has("page_tab_body"));

    // The sidebar opens a popped page over the tab that shows, in each order.
    try s.click("page_tab_profiler");
    try s.click("side_usage");
    try testing.expectEqual(.usage, s.app.page_tabs.active);
    try testing.expect(s.app.usage_page.shown and !s.app.profiler.open);
    s.app.open_profiler(s.ctx);
    try s.settle();
    try testing.expectEqual(.profiler, s.app.page_tabs.active);
    try testing.expect(!s.app.usage_page.shown and s.app.profiler.open);
}

/// The saved format of the review that found the loss: own text, an argument and a weighted fill.
const CUSTOM_FORMAT = "build {model}|{usage:wk}{fill:2}{cost}";
/// What Convert keeps of it: each field in its zone.
const CONVERTED_FORMAT = "{model} {fill} {usage} {fill} {cost}";

fn open_customizer(s: *Screen) !void {
    const row = try s.rect("status");
    for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
        try s.renderer.push(.{ .mouse = .{
            .position = row.center(),
            .button = .right,
            .action = action,
        } });
    }
    try s.settle();
    try testing.expect(s.has("status_customizer"));
}

/// Clicks each zone of the first items; none of the clicks changes the custom format.
fn expect_zones_locked(s: *Screen) !void {
    for ([_][]const u8{ "context", "tokens", "cost", "model" }) |item| {
        for ([_][]const u8{ "left", "center", "right", "hidden" }) |zone| {
            var buffer: [64]u8 = undefined;
            try s.click(try std.mem.print(&buffer, "status_zone_{s}_{s}", .{ item, zone }));
            try testing.expectEqualStrings(CUSTOM_FORMAT, s.app.status_format.value());
        }
    }
}

/// The note of a locked format and the two actions that end the lock show in full.
fn expect_lock_fits(s: *Screen) !void {
    try testing.expect(s.shows("Custom format: zones drop parts of it"));
    const note = try s.rect("status_zones_note");
    const convert = try s.rect("status_zones_convert");
    const reset = try s.rect("status_zones_reset");
    const right = try s.rect("status_zone_context_hidden");
    try testing.expect(note.x + note.width <= right.x + right.width);
    try testing.expectEqual(convert.y, reset.y);
    try testing.expect(convert.x + convert.width <= reset.x);
    try testing.expect(reset.x + reset.width <= right.x + right.width);
}

test "status customizer: a custom format changes only by Convert or Reset" {
    const default = @import("../../layouts/status/status_format.zig").DEFAULT;
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1000, .height = 900 }, 1);
    try s.click("settings_close");
    try testing.expectEqualStrings("", s.app.status_format.value());
    s.app.status_format.restore(CUSTOM_FORMAT);
    try open_customizer(&s);
    try expect_lock_fits(&s);
    try expect_zones_locked(&s);

    const line = try s.rect("status_zone_context_left");
    try s.click("status_zones_convert");
    try testing.expectEqualStrings(CONVERTED_FORMAT, s.app.status_format.value());
    try testing.expect(!s.has("status_zones_convert"));
    try testing.expectEqual(line.y, (try s.rect("status_zone_context_left")).y);
    try s.click("status_zone_model_right");
    try testing.expectEqualStrings(
        "{fill} {usage} {fill} {cost} · {model}",
        std.mem.trim(u8, s.app.status_format.value(), " "),
    );

    // Reset works on a custom format too, also when its fields are in the default zones.
    for ([_][]const u8{ CUSTOM_FORMAT, "build " ++ default }) |format| {
        s.app.status_format.restore(format);
        try s.settle();
        try s.click("status_zones_reset");
        try testing.expectEqualStrings("", s.app.status_format.value());
    }
}

test "settings window: the zones keep a custom status format until Convert or Reset" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 1400 }, 1);
    s.app.status_format.restore(CUSTOM_FORMAT);
    s.app.settings_window.open_page(.status_bar);
    try s.settle();
    try testing.expect(s.has("sfmt_custom_banner"));
    try testing.expect(s.shows("Custom format: zones drop parts of it"));
    const banner = try s.rect("sfmt_custom_banner");
    const note = try s.rect("status_zones_note");
    const convert = try s.rect("status_zones_convert");
    const reset = try s.rect("status_zones_reset");
    try testing.expect(note.x + note.width <= convert.x);
    try testing.expectEqual(convert.y, reset.y);
    try testing.expect(convert.x + convert.width <= reset.x);
    try testing.expect(reset.x + reset.width <= banner.x + banner.width);

    // Zone pills, separator toggle, and Widget Palette stay locked on custom formats.
    for ([_][]const u8{
        "sfmt_pal_model",
        "sfmt_pal_branch",
        "sfmt_pal_context",
        "sfmt_sep_toggle",
        "sfmt_rm_left_0",
        "sfmt_right_left_0",
    }) |tag| {
        if (s.has(tag)) try s.click(tag);
        try testing.expectEqualStrings(CUSTOM_FORMAT, s.app.status_format.value());
    }

    try s.click("status_zones_convert");
    try testing.expectEqualStrings(CONVERTED_FORMAT, s.app.status_format.value());
    try testing.expect(!s.has("status_zones_convert"));

    s.app.status_format.restore(CUSTOM_FORMAT);
    try s.settle();
    try s.click("status_zones_reset");
    try testing.expectEqualStrings("", s.app.status_format.value());
    try s.click("sfmt_pal_model");
    try testing.expect(s.app.status_format.value().len > 0);
}

test "status customizer: a page tab over the chat closes it" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("settings_pop_out");
    try s.click("page_tab_chat");
    try open_customizer(&s);
    s.app.toggle_settings_window(s.ctx);
    try s.settle();
    try testing.expect(s.has("page_tab_body"));
    try testing.expect(!s.app.status.customizer.open);
    // The first Escape goes to the page, not to the hidden card.
    try s.press(.escape);
    try testing.expect(!s.has("page_tab_body"));
    try testing.expect(!s.has("status_customizer"));
}

test "settings window: a popped Profiler closes when the session changes" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("settings_close");
    s.app.open_profiler(s.ctx);
    try s.settle();
    try s.click("profiler_pop_out");
    try s.app.set_current("s_settings");
    try s.settle();
    try testing.expect(s.has("page_tab_profiler") and s.app.profiler.open);

    try s.app.set_sessions(&.{
        .{ .id = "s_settings", .title = "Draft", .status = .idle },
        .{ .id = "s_other", .title = "Other", .status = .idle },
    });
    try s.app.set_current("s_other");
    try s.settle();
    try testing.expect(!s.has("page_tab_profiler") and !s.has("page_tab_body"));
    try testing.expect(!s.app.profiler.open and !s.app.profiler.popped);

    // The next open asks for the profile of the new session.
    s.app.open_profiler(s.ctx);
    try testing.expectEqualStrings("s_other", s.app.profiler.take_fetch().?);
}

test "settings window: a popped tab opens at a page without the old query and confirm" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    s.app.palette.providers.loaded = true;
    s.app.palette.providers.claude.known = true;
    try s.click("settings_pop_out");
    try s.query("theme");
    try testing.expect(s.app.settings_window.len > 0);
    s.app.settings_window.confirm = true;
    try s.click("page_tab_chat");
    try s.click("first_setup");
    try testing.expect(s.app.settings_window.popped and s.has("page_tab_body"));
    try testing.expectEqual(.providers, s.app.settings_window.schema_page);
    try testing.expectEqual(0, s.app.settings_window.len);
    try testing.expect(!s.app.settings_window.confirm);
}

test "status customizer: right click opens it, a zone moves its item, Reset and Escape" {
    const zones = @import("../../layouts/status/status_zones.zig");
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.click("settings_close");
    try testing.expect(!s.has("status_customizer"));
    const row = try s.rect("status");
    try open_customizer(&s);
    const card = try s.rect("status_customizer");
    try testing.expect(card.y >= 0 and card.y + card.height <= row.y);

    const before: zones.ZoneLayout = .parse(s.app.status_format.value());
    const target: zones.StatusZone = if (before.zones.get(.model) == .right) .left else .right;
    try s.click(if (target == .right) "status_zone_model_right" else "status_zone_model_left");
    const after: zones.ZoneLayout = .parse(s.app.status_format.value());
    try testing.expectEqual(target, after.zones.get(.model));
    try testing.expect(s.has("status_customizer"));

    try s.press(.escape);
    try testing.expect(!s.has("status_customizer"));
    try testing.expectEqualStrings("Keep my draft", s.app.composer.text());
}
