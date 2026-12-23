//! The app screens through the ymui testing renderer, in both metric sets: the sidebar at a
//! wide and a narrow width and Ctrl+B on each, the sidebar keys, and the timeline of a fixed
//! snapshot with markdown, nested tool calls and an open call, and the patches of edits.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../app.zig");
const timeline_view = @import("../pages/chat/timeline/timeline_view.zig");
const toasts_file = @import("../layouts/shell/toasts.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const Metrics = titan.Metrics;
const App = app_file.App;
const gpa = testing.allocator;

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .running },
    .{ .id = "s_beta", .status = .idle },
    .{ .id = "s_gamma", .title = "Write the docs", .status = .interrupted },
};

const cells_wide: Metrics = .cells(120, 10);
const cells_narrow: Metrics = .cells(80, 10);
const pixels_wide: Metrics = .pixels(.{ .width = 1000, .height = 200 }, 1);
const pixels_narrow: Metrics = .pixels(.{ .width = 700, .height = 200 }, 1);

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("../testdata/" ++ name), actual);
}

/// The app with the fixed session list; `s_beta` is open.
fn fixed_app(app: *App) !void {
    app.* = .init(gpa);
    errdefer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_beta");
}

const ctrl_b: titan.event.Data = .{
    .key = .{ .code = .codepoint, .codepoint = 'b', .mods = .{ .ctrl = true } },
};

/// The record of the sidebar frame at `frame_metrics`, after Ctrl+B when `toggle`.
fn sidebar_frame(comptime name: []const u8, frame_metrics: Metrics, toggle: bool) !void {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const shown = app.sidebar_visible(&frame_metrics);
    if (toggle) {
        try t.push(ctrl_b);
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(!shown, app.sidebar_visible(&frame_metrics));
    }
    try testing.expectEqual(shown != toggle, ctx.find_tag("sidebar") != null);
    try expect_golden(name, t.recorded());
}

test "app sidebar: wide and narrow frames and Ctrl+B toggle in cells and pixels" {
    const Case = struct {
        golden: []const u8,
        metrics: Metrics,
        toggle: bool,
    };
    const cases = [_]Case{
        .{ .golden = "sidebar_wide_cells.txt", .metrics = cells_wide, .toggle = false },
        .{ .golden = "sidebar_narrow_cells.txt", .metrics = cells_narrow, .toggle = false },
        .{ .golden = "sidebar_wide_toggle_cells.txt", .metrics = cells_wide, .toggle = true },
        .{ .golden = "sidebar_narrow_toggle_cells.txt", .metrics = cells_narrow, .toggle = true },
        .{ .golden = "sidebar_wide_pixels.txt", .metrics = pixels_wide, .toggle = false },
        .{ .golden = "sidebar_narrow_pixels.txt", .metrics = pixels_narrow, .toggle = false },
        .{ .golden = "sidebar_wide_toggle_pixels.txt", .metrics = pixels_wide, .toggle = true },
        .{ .golden = "sidebar_narrow_toggle_pixels.txt", .metrics = pixels_narrow, .toggle = true },
    };
    inline for (cases) |case| {
        try sidebar_frame(case.golden, case.metrics, case.toggle);
    }
}

test "app sidebar: a narrow pixel card keeps its allocated width" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 480 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const card = try box_of(ctx, "sidebar_card");
    const body = try box_of(ctx, "sidebar");
    const compose = try box_of(ctx, "side_new_session");
    try testing.expectEqual(card.width, body.width);
    try testing.expect(compose.x + compose.width <= card.x + card.width);
    // The card keeps its least width, so its search field has a name.
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Search\"") != null);

    t.frame_metrics = pixels_narrow;
    _ = try t.settle(ctx, &app);
    const clipped_card = try box_of(ctx, "sidebar_card");
    const toolbar = try box_of(ctx, "side_search_row");
    try testing.expectEqual(clipped_card.width, (try box_of(ctx, "sidebar")).width);
    // The least width holds the whole toolbar: nothing is clipped.
    try testing.expect(toolbar.width <= clipped_card.width);
    try testing.expectEqual(
        titan.IconButton.DEFAULT_SIDE,
        (try box_of(ctx, "side_new_session")).width,
    );
}

test "app sidebar: the search row follows the list's edges, its top gap equals its side gap" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    var search_icon: ?titan.metrics.Rect = null;
    var pen_icon: ?titan.metrics.Rect = null;
    var folder_icon: ?titan.metrics.Rect = null;
    var chevron_icon: ?titan.metrics.Rect = null;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = frame.user_data(cmd) orelse continue;
        switch (data.icon) {
            .oct_search => search_icon = cmd.box,
            .square_pen => if (pen_icon == null) {
                pen_icon = cmd.box;
            },
            .oct_folder => if (folder_icon == null) {
                folder_icon = cmd.box;
            },
            .oct_chevron_down, .oct_chevron_right => if (chevron_icon == null) {
                chevron_icon = cmd.box;
            },
            else => {},
        }
    }
    // The painted sidebar card, the field and the first project's header ("Sessions").
    const body = try box_of(ctx, "sidebar");
    const field = try box_of(ctx, "side_search");
    const project = try box_of(ctx, "project_0");
    try testing.expectEqual(project.x, field.x);
    try testing.expectEqual(folder_icon.?.x, search_icon.?.x);
    try testing.expectEqual(
        chevron_icon.?.x + chevron_icon.?.width,
        pen_icon.?.x + pen_icon.?.width,
    );
    try testing.expectEqual(field.x - body.x, field.y - body.y);
    try testing.expectEqual(12, field.y - body.y);
}

test "app sidebar: Up and Down select in range, Enter opens, n makes a session" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, cells_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // The open session is selected.
    try testing.expectEqual(1, app.selected);
    try testing.expect(app.is_current(1));
    try t.press_key(.up, .{});
    try t.press_key(.up, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.selected);
    for (0..4) |_| try t.press_key(.down, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(2, app.selected);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());

    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.create, app.take_intent());
    // The new session's prompt goes to the composer; Tab gives the keys back to the sidebar.
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.sidebar, app.focus);

    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .open = 2 }, app.take_intent());
    try testing.expectEqual(app_file.Pane.composer, app.focus);

    // In the composer `n` is text, not a command; Tab gives the keys back to the sidebar.
    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try testing.expectEqualStrings("n", app.composer.text());
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.sidebar, app.focus);
}

// no reference test: git grep -niE 'test.*(pick_folder|folder.*shortcut)' a0301b53d -- src/gui
test "open folder route: the icon and shortcut request the same chooser" {
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root("/p");
    app.composer.set_text("Keep this draft");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.take_folder_picker());
    try t.click_tag(ctx, "side_open_folder");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.take_folder_picker());
    // The platform gives back no path on cancel. No session or draft state changes.
    try testing.expect(!app.take_folder_picker());
    try testing.expectEqualStrings("/p", app.project_root());
    try testing.expectEqualStrings("Keep this draft", app.composer.text());
    try testing.expect(app.current() == null);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());

    const mods: titan.event.Modifiers = .{ .super = true };
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'o', .mods = mods } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.take_folder_picker());
}

test "app sidebar: a click on a row opens its session" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "session_0");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .open = 0 }, app.take_intent());
    try testing.expectEqual(0, app.selected);
}

/// `count` sessions, newest first, one minute apart; the first one is `from` minutes old.
fn list_page(arena: std.mem.Allocator, from: u32, count: u32) ![]wire.SessionSummary {
    const page = try arena.alloc(wire.SessionSummary, count);
    for (page, from..) |*row, age| {
        const minute = 60 * 24 * 20 - age;
        row.* = .{
            .id = try arena.print("s_{d}", .{age}),
            .status = .idle,
            .last_active = try arena.print("2026-11-{d:0>2}T{d:0>2}:{d:0>2}:00.000Z", .{
                1 + minute / (60 * 24), (minute / 60) % 24, minute % 60,
            }),
        };
    }
    return page;
}

/// The host's cursor after `page`.
fn page_cursor(arena: std.mem.Allocator, page: []const wire.SessionSummary) ![]const u8 {
    const last = page[page.len - 1];
    return arena.print("{d}:{s}", .{ sidebar.epoch_seconds(last.last_active).? * 1000, last.id });
}

test "app sidebar: pages load past 4096 sessions; a live update keeps them and the selection" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const paging = &app.side.projects[0].paging;
    const first = try list_page(arena, 1, 200);
    try app.refresh_sessions(first, 0, try page_cursor(arena, first));
    for (1..25) |index| {
        const page = try list_page(arena, @intCast(index * 200 + 1), 200);
        try app.append_sessions(page, 0);
        paging.set_cursor(try page_cursor(arena, page));
    }
    try testing.expectEqual(5000, app.session_count());
    const cursor = try arena.dupe(u8, paging.cursor().?);
    app.selected = app.find_session("s_3000").?;

    // s_4000 becomes the newest one, and s_50 is deleted.
    const moved = try list_page(arena, 0, 200);
    moved[0].id = "s_4000";
    std.mem.swap(wire.SessionSummary, &moved[50], &moved[199]);
    const newest = moved[0..199];
    std.mem.sort(wire.SessionSummary, newest[1..], {}, struct {
        fn newer(_: void, a: wire.SessionSummary, b: wire.SessionSummary) bool {
            return std.mem.order(u8, a.last_active, b.last_active) == .gt;
        }
    }.newer);
    try app.refresh_sessions(newest, 0, try page_cursor(arena, newest));
    try testing.expectEqual(4999, app.session_count());
    try testing.expectEqual(null, app.find_session("s_50"));
    try testing.expectEqual(0, app.find_session("s_4000").?);
    try testing.expectEqualStrings("s_3000", app.session_id(app.selected));
    // The next page goes on after the last loaded one.
    try testing.expectEqualStrings(cursor, paging.cursor().?);
    // A page that has loaded rows again adds none of them twice.
    try app.append_sessions(try list_page(arena, 4901, 200), 0);
    try testing.expectEqual(5099, app.session_count());
}

test "app sidebar: a newest page that does not meet the loaded rows pages through the gap" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const loaded = try list_page(arena, 1000, 200);
    try app.refresh_sessions(loaded, 0, try page_cursor(arena, loaded));
    const newest = try list_page(arena, 1, 200);
    const next = try page_cursor(arena, newest);
    try app.refresh_sessions(newest, 0, next);
    try testing.expectEqual(400, app.session_count());
    try testing.expectEqualStrings(next, app.side.projects[0].paging.cursor().?);
}

test "app sidebar: the list refuses a long id" {
    var app: App = .init(gpa);
    defer app.deinit();
    const long_id = "s_" ++ @as([app_file.SESSION_ID_BYTES_MAX]u8, @splat('x'));
    try testing.expectError(error.SessionIdTooLong, app.set_sessions(&.{.{ .id = long_id, .status = .idle }}));
    try testing.expectError(error.SessionIdTooLong, app.set_current(long_id));
}

const sidebar = @import("../layouts/sidebar/sidebar.zig");

/// Two projects and an empty one; the first has a pinned session and more sessions than it
/// lists. The ages count from the fixture's clock.
const sections_sessions = [_]wire.SessionSummary{
    .{
        .id = "s_pin",
        .title = "Release checklist",
        .status = .idle,
        .last_active = "2026-11-21T09:00:00.000Z",
    },
    .{
        .id = "s_beta",
        .title = "Add a frame capture to the GUI",
        .status = .running,
        .last_active = "2026-11-22T09:57:00.000Z",
    },
    .{
        .id = "s_alpha",
        .title = "Fix the parser tests and the long title that needs a cut",
        .status = .idle,
        .last_active = "2026-11-22T09:40:00.000Z",
    },
    .{
        .id = "s_gamma",
        .title = "Review the release notes",
        .status = .interrupted,
        .last_active = "2026-11-22T07:00:00.000Z",
    },
    .{
        .id = "s_delta",
        .title = "Write the docs",
        .status = .idle,
        .last_active = "2026-11-21T10:00:00.000Z",
    },
    .{
        .id = "s_eps",
        .title = "Bench the parser",
        .status = .idle,
        .last_active = "2026-11-19T10:00:00.000Z",
    },
    .{
        .id = "s_zeta",
        .title = "Old idea",
        .status = .idle,
        .last_active = "2026-10-20T10:00:00.000Z",
    },
    .{
        .id = "s_eta",
        .title = "Older idea",
        .status = .idle,
        .last_active = "2026-10-01T10:00:00.000Z",
    },
    .{
        .id = "s_draw",
        .title = "Draw the renderer",
        .status = .idle,
        .last_active = "2026-11-22T08:00:00.000Z",
    },
};

const sections_fixture: sidebar.Fixture = .{
    .now = "2026-11-22T10:00:00.000Z",
    .projects = &.{
        .{ .name = "ymir", .branch = "main" },
        .{ .name = "draw", .branch = "dev" },
        .{ .name = "notes" },
    },
    .rows = &.{
        .{ .id = "s_pin", .pinned = true },
        .{ .id = "s_alpha", .unread = true },
        .{ .id = "s_draw", .project = 1, .unread = true },
    },
};

fn sections_app(app: *App) !void {
    app.* = .init(gpa);
    errdefer app.deinit();
    try app.set_sessions(&sections_sessions);
    try app.set_current("s_beta");
    try sidebar.load_fixture(app, sections_fixture);
}

fn count_tags(ctx: *const Context, comptime prefix: []const u8) !u32 {
    var count: u32 = 0;
    for (0..sections_sessions.len) |index| {
        var buffer: [32]u8 = undefined;
        const tag = try std.mem.print(&buffer, prefix ++ "{d}", .{index});
        if (ctx.find_tag(tag) != null) count += 1;
    }
    return count;
}

// no reference test: `git grep -n -e 'btw_row' -e 'oracle_row' a0301b53d -- src/gui` finds no
// test of these rows; the proof is the frame record of the begin/end rows (sidebar.zig at
// 61239bbc), equal byte for byte.
test "sidebar: the Oracle and /btw rows of a session, at rest and on hover" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&sections_sessions);
    try app.set_current("s_beta");
    try sidebar.load_fixture(&app, .{
        .now = sections_fixture.now,
        .projects = sections_fixture.projects,
        .rows = &.{.{ .id = "s_beta", .has_btw = true, .has_oracle = true }},
    });
    for ([_]Metrics{
        .cells(150, 24),
        .pixels(.{ .width = 1400, .height = 900 }, 1),
        .pixels(.{ .width = 2800, .height = 1800 }, 2),
    }) |m| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m);
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try testing.expect(ctx.find_tag("oracle_row") != null);
        try testing.expect(ctx.find_tag("btw_row") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "\"Oracle\"") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "\"/btw\"") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "color=hover radius=round tag=btw_row") ==
            null);
        try t.move_to(ctx, "btw_row");
        _ = try t.settle(ctx, &app);
        try testing.expect(std.mem.find(u8, t.recorded(), "color=hover radius=round tag=btw_row") !=
            null);
    }
}

/// The tag of a sidebar line that draws a row fill; null for other lines.
fn fill_row_tag(line: sidebar.Line, buffer: []u8) ?[]const u8 {
    return switch (line) {
        .project => |head| std.mem.print(buffer, "project_{d}", .{head.project}) catch null,
        .session => |session| std.mem.print(buffer, "session_{d}", .{session.index}) catch null,
        else => null,
    };
}

// no reference test: rule A11 of the ymir-ui skill (user reports 12-03/04, queue item GUI-DROPPED):
// adjacent sidebar rows keep Space.menu_row_gap between them and the hover fill stays
// Space.menu_hover_inset from the card edges.
test "sidebar: rows keep the menu row gap and the hover fill keeps the card inset" {
    var app: App = undefined;
    try sections_app(&app);
    defer app.deinit();
    for ([_]Metrics{
        .pixels(.{ .width = 1400, .height = 900 }, 1),
        .pixels(.{ .width = 2800, .height = 1800 }, 2),
    }) |m| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, m);
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        const gap = m.gap(.menu_row_gap);
        const inset = m.gap(.menu_hover_inset);
        var pairs: u32 = 0;
        var above: ?titan.metrics.Rect = null;
        for (app.side.lines()) |item| {
            var buffer: [32]u8 = undefined;
            const tag = fill_row_tag(item.line, &buffer) orelse {
                above = null;
                continue;
            };
            const box = try box_of(ctx, tag);
            if (above) |previous| {
                try testing.expect(box.y - (previous.y + previous.height) >= gap);
                pairs += 1;
            }
            above = box;
        }
        try testing.expect(pairs >= 3);
        // The hover fill is the row's box, inset from the card's sides.
        try t.move_to(ctx, "session_2");
        _ = try t.settle(ctx, &app);
        const row = try box_of(ctx, "session_2");
        const list = try box_of(ctx, "sessions");
        var fills: u32 = 0;
        for (ctx.commands.items) |c| {
            if (c.kind != .rectangle or c.data == .none) continue;
            if (ctx.data.items[@backingInt(c.data)].color != .hover) continue;
            if (!std.meta.eql(c.box, row)) continue;
            fills += 1;
            try testing.expect(c.box.x - list.x >= inset);
            try testing.expect(list.x + list.width - (c.box.x + c.box.width) >= inset);
        }
        try testing.expectEqual(1, fills);
    }
}

test "sidebar: asking Oracle row and card show needs you, title and description" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&sections_sessions);
    try app.set_current("s_beta");
    try sidebar.load_fixture(&app, .{
        .now = sections_fixture.now,
        .projects = sections_fixture.projects,
        .rows = &.{.{ .id = "s_beta", .has_oracle = true }},
    });
    const idx = app.find_session("s_beta") orelse return error.MissingSession;
    app.sessions.items[idx].set_oracle(
        "Resolve waiting subagent questions",
        "Answer waiting subagents from the main session context.",
    );
    app.sessions.items[idx].oracle_status = .waiting;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Oracle: needs you\"") != null);
    try t.move_to(ctx, "oracle_row");
    _ = try t.settle(ctx, &app);
    try testing.expect(
        std.mem.find(u8, t.recorded(), "\"Resolve waiting subagent questions\"") != null,
    );
    try testing.expect(std.mem.find(
        u8,
        t.recorded(),
        "Description: Answer waiting subagents from the",
    ) != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Now:") != null);
}

test "sidebar: sections, rows and subagent tree" {
    var app: App = undefined;
    try sections_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(150, 24));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // The search row: the field and its three icons; the gear at the bottom.
    const tags = [_][]const u8{
        "side_search",
        "side_active_only",
        "side_open_folder",
        "side_new_session",
        "side_settings",
    };
    for (tags) |tag| {
        try testing.expect(ctx.find_tag(tag) != null);
    }
    // Pinned, then a group per project; the empty project is folded.
    try testing.expect(ctx.find_tag("pinned") != null);
    for ([_][]const u8{ "project_0", "project_1", "project_2" }) |tag| {
        try testing.expect(ctx.find_tag(tag) != null);
    }
    const lines = app.side.lines();
    try testing.expect(lines[0].line == .pinned_head);
    try testing.expectEqual(0, lines[1].line.session.index);
    try testing.expect(lines[1].line.session.show_project);
    // The pinned row, 5 of project 0's 7 rows with the open one, and project 1's row.
    try testing.expectEqual(7, try count_tags(ctx, "session_"));
    const record = t.recorded();
    try testing.expect(std.mem.find(u8, record, "\"Show 2 more\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"ymir\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"main\"") != null);
    // A long title is cut with "…"; the ages count from the fixture's clock.
    try testing.expect(std.mem.find(u8, record, "…\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"3m\"") != null);
    try testing.expect(std.mem.find(u8, record, "\"1d\"") != null);
    try expect_golden("sidebar_sections_cells.txt", record);

    // "Show 2 more" lists all; "Show less" goes back.
    try t.click_tag(ctx, "show_more");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(9, try count_tags(ctx, "session_"));
    try testing.expect(ctx.find_tag("show_less") != null);
    try t.click_tag(ctx, "show_less");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(7, try count_tags(ctx, "session_"));

    // A click on a header folds its project.
    try t.click_tag(ctx, "project_1");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(6, try count_tags(ctx, "session_"));

    // Pinned rows stay visible; the eye filters the project rows.
    try t.click_tag(ctx, "side_active_only");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.side.active_only);
    try testing.expectEqual(2, try count_tags(ctx, "session_"));
    try testing.expect(ctx.find_tag("session_0") != null);
}

/// The row `index` is in the Pinned section at the top of the sidebar.
fn pinned_row(app: *const App, index: u32) bool {
    const lines = app.side.lines();
    if (lines.len == 0 or lines[0].line != .pinned_head) return false;
    for (lines[1..]) |entry| {
        if (entry.line != .session) return false;
        if (entry.line.session.index == index) return true;
    }
    return false;
}

/// Right-click on the row with `row_tag`, then the menu's Pin or Unpin.
fn menu_pin(t: *Testing, ctx: *Context, app: *App, row_tag: []const u8) !void {
    const at = try Testing.center_of(ctx, row_tag);
    try t.push(.{ .mouse = .{ .button = .right, .action = .press, .position = at } });
    try t.push(.{ .mouse = .{ .button = .right, .action = .release, .position = at } });
    _ = try t.settle(ctx, app);
    // Away from the row: its own pin button has the menu row's tag.
    try t.push(.{ .motion = .{ .position = .{ .x = 1000, .y = 800 } } });
    _ = try t.settle(ctx, app);
    try t.click_tag(ctx, "session_pin");
    _ = try t.settle(ctx, app);
}

/// The hover pin button of the row with `row_tag`.
fn button_pin(t: *Testing, ctx: *Context, app: *App, row_tag: []const u8) !void {
    try t.move_to(ctx, row_tag);
    _ = try t.settle(ctx, app);
    try t.click_tag(ctx, "session_pin");
    _ = try t.settle(ctx, app);
}

const pin_state = @import("../state/state.zig");

// reference: src/gui/app_ctxmenu.odin:258 (the menu's Pin), src/gui/app_sidebar.odin:787 (the
// row's pin button) and src/gui/app_state.odin:321: both toggle the one pinned_sessions list.
test "sidebar: session pin from the menu and the row button, and unpin" {
    var app: App = undefined;
    try sections_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const pins = &app.ui_state.pinned_sessions;
    try testing.expect(pinned_row(&app, 0));
    try testing.expect(!pinned_row(&app, 2));
    // The menu's Pin on s_alpha: the Pinned section lists it, the saved list keeps it.
    try menu_pin(&t, ctx, &app, "session_2");
    try testing.expect(pinned_row(&app, 2));
    try testing.expect(pin_state.is_pinned(pins.items, "s_alpha"));
    // The menu's Unpin on the pinned s_pin: it goes back to its project.
    try menu_pin(&t, ctx, &app, "session_0");
    try testing.expect(!pinned_row(&app, 0));
    try testing.expect(!pin_state.is_pinned(pins.items, "s_pin"));
    // The row's pin button unpins s_alpha, then pins it again.
    try button_pin(&t, ctx, &app, "session_2");
    try testing.expect(!pinned_row(&app, 2));
    try testing.expect(!pin_state.is_pinned(pins.items, "s_alpha"));
    try button_pin(&t, ctx, &app, "session_2");
    try testing.expect(pinned_row(&app, 2));
    try testing.expect(pin_state.is_pinned(pins.items, "s_alpha"));
    // The menu's Unpin after the button's Pin.
    try menu_pin(&t, ctx, &app, "session_2");
    try testing.expect(!pinned_row(&app, 2));
    try testing.expectEqual(0, pins.items.len);
}

/// A click as a hand makes it: the press and the release reach the app in two frames, and
/// each frame settles. `Testing.click` puts both in one frame.
fn click_apart(
    t: *Testing,
    ctx: *Context,
    app: *App,
    tag: []const u8,
    button: titan.event.MouseButton,
) !void {
    const at = try Testing.center_of(ctx, tag);
    try t.push(.{ .motion = .{ .position = at } });
    _ = try t.settle(ctx, app);
    try t.push(.{ .mouse = .{ .button = button, .action = .press, .position = at } });
    _ = try t.settle(ctx, app);
    try t.push(.{ .mouse = .{ .button = button, .action = .release, .position = at } });
    _ = try t.settle(ctx, app);
}

/// Hover the row with `row_tag`: its pin button is drawn inside the row. Then the press gives
/// the button the capture, so the row is not hovered; the button stays until the release.
fn pin_apart(t: *Testing, ctx: *Context, app: *App, row_tag: []const u8) !void {
    try t.move_to(ctx, row_tag);
    _ = try t.settle(ctx, app);
    const row = try box_of(ctx, row_tag);
    const button = try box_of(ctx, "session_pin");
    try testing.expect(button.x >= row.x and button.x + button.width <= row.x + row.width);
    try testing.expect(button.y >= row.y and button.y + button.height <= row.y + row.height);
    const at = try Testing.center_of(ctx, "session_pin");
    try t.push(.{ .motion = .{ .position = at } });
    _ = try t.settle(ctx, app);
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = at } });
    _ = try t.settle(ctx, app);
    try testing.expectEqual(row, try box_of(ctx, row_tag));
    try testing.expectEqual(button, try box_of(ctx, "session_pin"));
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = at } });
    _ = try t.settle(ctx, app);
}

fn unpin_apart(width: f32) !void {
    var app: App = undefined;
    try sections_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = width, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const pins = &app.ui_state.pinned_sessions;
    try testing.expect(pinned_row(&app, 0));
    // The pin button of the pinned s_pin: it goes back to its project.
    try pin_apart(&t, ctx, &app, "session_0");
    try testing.expect(!pinned_row(&app, 0));
    try testing.expect(!pin_state.is_pinned(pins.items, "s_pin"));
    // The same button pins it again.
    try pin_apart(&t, ctx, &app, "session_0");
    try testing.expect(pinned_row(&app, 0));
    try testing.expect(pin_state.is_pinned(pins.items, "s_pin"));
    // The menu of the pinned row says Unpin, and its click unpins.
    try click_apart(&t, ctx, &app, "session_0", .right);
    try testing.expect(app.side.ctx_menu.open);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "\"Unpin\"") != null);
    try t.push(.{ .motion = .{ .position = .{ .x = width - 20, .y = 880 } } });
    _ = try t.settle(ctx, &app);
    try click_apart(&t, ctx, &app, "session_pin", .left);
    try testing.expect(!pinned_row(&app, 0));
    // The GUI state saves this list as it is (ui/gui/state_bridge.zig capture).
    try testing.expectEqual(0, pins.items.len);
}

// The user could not unpin a session: the row's pin button is drawn while the row is hovered,
// and a press moves the capture to the button, so the row was not hovered in the next frame,
// the button was gone and its release was lost.
test "sidebar: a pinned row unpins by its button and its menu with the press and release apart" {
    try unpin_apart(1000);
    try unpin_apart(1400);
}

test "sidebar: Up and Down follow the drawn rows" {
    var app: App = undefined;
    try sections_app(&app);
    defer app.deinit();
    app.selected = 0;
    // The pinned row, then project 0's rows in their order.
    sidebar.step(&app, .down);
    try testing.expectEqual(1, app.selected);
    sidebar.step(&app, .up);
    try testing.expectEqual(0, app.selected);
    sidebar.step(&app, .up);
    try testing.expectEqual(0, app.selected);
    // A row behind "Show 2 more" is not a stop: the next is project 1's row.
    app.selected = 5;
    sidebar.step(&app, .down);
    try testing.expectEqual(8, app.selected);
}

test "sidebar: a fixture with an unknown session or project is refused" {
    var app: App = undefined;
    try sections_app(&app);
    defer app.deinit();
    try testing.expectError(
        error.UnknownSession,
        sidebar.load_fixture(&app, .{ .rows = &.{.{ .id = "s_none" }} }),
    );
    try testing.expectError(
        error.UnknownProject,
        sidebar.load_fixture(&app, .{ .rows = &.{.{ .id = "s_pin", .project = 1 }} }),
    );
    try testing.expectError(error.BadTime, sidebar.load_fixture(&app, .{ .now = "yesterday" }));
}

/// The box of the element with `tag` in the last layout.
fn box_of(ctx: *const Context, tag: []const u8) !titan.metrics.Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

// no reference test: the user's trial on main d173faac showed the composer cut at the window's
// bottom while the host strip showed; `rg host_status` finds no layout test.
test "app frame: the host status strip keeps the composer inside the window" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const size: titan.metrics.Size = .{ .width = 960, .height = 525 };
    var t: Testing = .init(gpa, .pixels(size, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const plain = try box_of(ctx, "composer_area");
    app.host_status.state = .failed;
    app.host_status.set_detail("FileNotFound");
    _ = try t.settle(ctx, &app);
    const strip = try box_of(ctx, "host_status");
    const area = try box_of(ctx, "composer_area");
    // The strip takes its height from the timeline: the composer keeps its bottom edge.
    try testing.expect(strip.height > 0);
    try testing.expectEqual(plain.y + plain.height, area.y + area.height);
    try testing.expect(area.y + area.height <= size.height);
}

fn command_key(codepoint: u21) titan.event.Data {
    return .{ .key = .{ .code = .codepoint, .codepoint = codepoint, .mods = .{ .super = true } } };
}

/// The frame of the fixed app with a project name at `frame_metrics`.
fn frame_app(app: *App) !void {
    try fixed_app(app);
    app.set_project("ymir");
}

// reference: src/gui/app_center.odin:173-203 (draw_ymir_exited: the strip above the composer,
// a danger dot, "The agent exited" and Restart, i18n.odin:1708, 1734, 1740)
test "center: an exited agent shows a strip with Restart above the composer" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "The agent exited") == null);
    app.agent_exited = true;
    _ = try t.settle(ctx, &app);
    const strip = try box_of(ctx, "ymir_exited");
    const composer = try box_of(ctx, "composer");
    try testing.expect(strip.y + strip.height <= composer.y);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=danger \"The agent exited\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Restart\"") != null);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try t.click_tag(ctx, "ymir_restart");
    _ = try t.settle(ctx, &app);
    // The click does what a click on the open session in the sidebar does.
    try testing.expectEqual(app_file.Intent{ .open = 1 }, app.take_intent());
}

test "app frame: three cards, breadcrumb and toggles" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // The title strip over the whole width; the cards under it with a gap of 2 around each.
    const title = try box_of(ctx, "title");
    try testing.expectEqual(2, title.x);
    try testing.expectEqual(1396, title.width);
    try testing.expectEqual(30, title.height);
    const sidebar_card = try box_of(ctx, "sidebar_card");
    const center_card = try box_of(ctx, "center_card");
    const right_card = try box_of(ctx, "right_card");
    try testing.expectEqual(256, sidebar_card.width);
    const search = try box_of(ctx, "side_search");
    // The search row is 12 px under the card's top, as far as the list's rows from its sides.
    try testing.expectEqual(sidebar_card.y + 2 + 12, search.y);
    try testing.expectEqual(32, search.height);
    const selected = try box_of(ctx, "session_1");
    try testing.expectEqual(sidebar_card.x + 8 + 4, selected.x);
    try testing.expectEqual(sidebar_card.width - 2 * (8 + 4), selected.width);
    try testing.expectEqual(30, selected.height);
    // The project row and session_0, each with the menu row gap after it (rule A11).
    try testing.expectEqual(search.y + search.height + 6 + 32 + 2 + 30 + 2, selected.y);
    var selected_rows: usize = 0;
    var records = std.mem.splitScalar(u8, t.recorded(), '\n');
    while (records.next()) |record| {
        if (std.mem.find(u8, record, "tag=session_") == null) continue;
        if (std.mem.find(u8, record, "color=selection") != null) selected_rows += 1;
    }
    try testing.expectEqual(1, selected_rows);
    try testing.expectEqual(32, sidebar_card.y);
    try testing.expectEqual(596, center_card.width);
    try testing.expectEqual(260, center_card.x);
    try testing.expectEqual(540, right_card.width);
    try testing.expectEqual(1398, right_card.x + right_card.width);
    // The breadcrumb is in the middle of the strip, between its two growing places.
    const project = try box_of(ctx, "crumb_project");
    const menu = try box_of(ctx, "session_menu");
    const pair = try box_of(ctx, "panel_pair");
    try testing.expect(menu.x > project.x);
    const left_space = project.x - (title.x + 8);
    const right_space = title.x + title.width - 3 - (menu.x + menu.width);
    try testing.expectApproxEqAbs(left_space, right_space, 1);
    try testing.expectEqual(title.x + title.width - 3, pair.x + pair.width);
    try testing.expectEqual(24, pair.height);
    try testing.expectEqual(46, pair.width);
    const main = try box_of(ctx, "main_tab");
    try testing.expectEqual(center_card.x, main.x);
    try testing.expectEqual(center_card.y + 2, main.y);
    try testing.expectEqual(30, main.height);
    try expect_golden("app_frame_pixels.txt", t.recorded());

    // Cmd+D hides the right pane, Cmd+B the sidebar; the center takes their place.
    try t.push(command_key('d'));
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("right_card") == null);
    try testing.expect(app.panels.hidden.get(.right));
    try t.push(command_key('b'));
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("sidebar_card") == null);
    try testing.expectEqual(1396, (try box_of(ctx, "center_card")).width);
    // The toggles show them again.
    try t.click_tag(ctx, "toggle_side");
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "toggle_diff");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("sidebar_card") != null);
    try testing.expect(ctx.find_tag("right_card") != null);
    // A held key does not repeat the toggle.
    var held = command_key('d');
    held.key.action = .repeat;
    try t.push(held);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("right_card") != null);
}

test "app frame: Shift+Tab enters the title strip and the tabs, Tab goes on to the sidebar" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    app.focus = .composer;
    var steps: u32 = 0;
    while (ctx.focus != ctx.find_tag("toggle_side").?) : (steps += 1) {
        try testing.expect(steps < 32);
        try t.press_key(.tab, .{ .shift = true });
        _ = try t.settle(ctx, &app);
    }
    try testing.expectEqual(.chrome, app.focus);
    steps = 0;
    while (app.focus == .chrome) : (steps += 1) {
        try testing.expect(steps < 32);
        try t.press_key(.tab, .{});
        _ = try t.settle(ctx, &app);
    }
    try testing.expectEqual(.sidebar, app.focus);
}

test "app frame: a narrow window hides the right pane, a toggle shows it for now" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 820, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("right_card") == null);
    // The sidebar gives way for the center, and stops at its least width.
    try testing.expectEqual(208, (try box_of(ctx, "sidebar_card")).width);
    try t.push(command_key('d'));
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("right_card") != null);
    // Shown for now: the saved choice stays.
    try testing.expect(!app.panels.hidden.get(.right));
    try testing.expect(app.panels.forced.get(.right));
}

test "app frame: the terminal form, all three cards at 150 columns" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(150, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(28, (try box_of(ctx, "sidebar_card")).width);
    try testing.expectEqual(45, (try box_of(ctx, "right_card")).width);
    try testing.expectEqual(1, (try box_of(ctx, "sidebar_card")).y);
    try expect_golden("app_frame_cells.txt", t.recorded());
}

/// A session with a user message, an agent message with a code block, a tool call with a
/// nested call, and a notice.
const snapshot_json =
    \\{"snapshot_seq":9,"session":{"id":"s_beta","status":"idle","last_seq":9},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Run the tests\nand fix them"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"I run them:\n```zig\nzig build test\n```\nDone."}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"script","args":{"code":"x"},"output":"two\nlines","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"failed","data":{"tool":"bash","args":{"command":"false"},"parent":"i_3","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_5","kind":"notice","status":"completed","data":{"level":"info","text":"Context folded"}}
    \\ ]}
;

// no reference test: git grep -n 'Start worktree' a0301b53d -- src/gui src/i18n finds none;
// lesson 128 puts the start view, not a prompt card, in a project without a session.
test "empty center panel: hint and tab underline at both scales" {
    for ([_]f32{ 1, 2 }) |density| {
        var app: App = .init(gpa);
        defer app.deinit();
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var metrics = Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
        metrics.density = density;
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        const theme = &ctx.options.theme;
        theme.colors.set(.pane_border, theme.rgba(.border));
        _ = try titan.renderer.run_frame(ctx, &t, &app);
        const view = try box_of(ctx, "start_view");
        try testing.expect(view.height > 400);
        try testing.expectEqual(null, app.current());
        try testing.expectEqual(app_file.Intent.none, app.take_intent());
        try testing.expect(ctx.find_tag("center_tabs") == null);
        try testing.expect(ctx.find_tag("right_card") == null);
        try testing.expect(ctx.find_tag("toggle_diff") == null);
        try testing.expect(ctx.find_tag("timeline") == null);
        try testing.expect(ctx.find_tag("composer_area") == null);
        try testing.expect(ctx.find_tag("prompt_card") == null);
        try testing.expect(ctx.find_tag("status_more") == null);
        try testing.expect(std.mem.find(u8, t.recorded(), "Send a prompt to start") == null);
        try testing.expect(std.mem.find(u8, t.recorded(), "Select model") != null);

        // An open session with an empty timeline draws the Main tab strip, underline, and hint.
        try app.set_sessions(&.{.{ .id = "s_empty", .title = "Empty", .status = .idle }});
        try app.set_current("s_empty");
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const strip = try box_of(ctx, "center_tabs");
        const tab = try box_of(ctx, "main_tab");
        const track = try box_of(ctx, "timeline");
        const session_line = try box_of(ctx, "active_tab_line");
        try testing.expectEqual(strip.y + strip.height, track.y);
        try testing.expectEqual(tab.x, session_line.x);
        try testing.expectEqual(tab.width, session_line.width);
        try testing.expectEqual(tab.y + tab.height, session_line.y + session_line.height);
        try testing.expectEqual(1, session_line.height);
        try testing.expect(session_line.width < strip.width);
        try expect_tab_underline_ink(&frame, theme, track, session_line);
        try expect_empty_panel_ink(&frame, theme, track, session_line);
    }
}

fn expect_tab_underline_ink(
    frame: *const titan.command.Frame,
    theme: *const titan.command.Theme,
    body: titan.metrics.Rect,
    line: titan.metrics.Rect,
) !void {
    var lines: u32 = 0;
    for (frame.commands) |command| switch (command.kind) {
        .rectangle => |fill| {
            if (command.box.y != line.y or command.box.height != line.height) continue;
            if (!std.meta.eql(fill.color, theme.rgba(.accent))) continue;
            try testing.expectEqual(line, command.box);
            lines += 1;
        },
        .border => |border| {
            if (command.box.y == body.y and command.box.width == body.width) {
                try testing.expectEqual(0, border.width.top);
            }
        },
        else => {},
    };
    try testing.expectEqual(1, lines);
}

fn expect_empty_panel_ink(
    frame: *const titan.command.Frame,
    theme: *const titan.command.Theme,
    track: titan.metrics.Rect,
    line: titan.metrics.Rect,
) !void {
    var hints: u32 = 0;
    var lines: u32 = 0;
    for (frame.commands) |command| switch (command.kind) {
        .text => |ink| {
            if (!track.contains(command.box.center())) continue;
            try testing.expectEqualStrings("Send a prompt to start", frame.bytes(ink.text));
            try testing.expectEqual(theme.rgba(.strong), ink.color);
            const indent = (track.width - command.box.width) / 2;
            try testing.expect(indent > 0);
            try testing.expectApproxEqAbs(track.x + indent, command.box.x, 0.5);
            const top = track.y + 40 + frame.metrics.gap(.md);
            try testing.expectEqual(top, command.box.y);
            hints += 1;
        },
        .rectangle => |fill| {
            if (command.box.y != line.y or command.box.height != line.height) continue;
            if (!std.meta.eql(fill.color, theme.rgba(.accent))) continue;
            try testing.expectEqual(line, command.box);
            lines += 1;
        },
        .border => |border| {
            if (command.box.y == track.y and command.box.width == track.width) {
                try testing.expectEqual(0, border.width.top);
            }
        },
        else => {},
    };
    try testing.expectEqual(1, hints);
    try testing.expectEqual(1, lines);
}

test "center: tabs, bubble and working line" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena.allocator(),
        snapshot_json,
        .{},
    );
    try app.timeline.load(arena.allocator(), snapshot);
    app.timeline.turn_status = .running;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 30));
    defer t.deinit();
    t.frame_ms = 0; // Compare the first sample, independent of layout passes.
    _ = try t.settle(ctx, &app);
    const tab = try box_of(ctx, "main_tab");
    const bubble = try box_of(ctx, "user_bubble");
    const list = try box_of(ctx, "timeline");
    try testing.expect(tab.y < bubble.y);
    try testing.expect(bubble.x > list.x + list.width / 2);
    try testing.expectEqual(list.x + list.width, bubble.x + bubble.width);
    // reference: src/gui/app_working.odin:19 ("Working for %s" of the clock, i18n.odin:840)
    try testing.expect(std.mem.find(u8, t.recorded(), "Working for 0:00") != null);
    // The script row has a failed nested call, so it is not routine and stays in view, out of
    // the Show Work fold. reference: src/gui/app_compact_live.odin:47-49
    try expect_golden("center_turn_cells.txt", t.recorded());
    app.timeline.turn_status = .completed;
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Working for") == null);
}

// reference: src/gui/app_working.odin:27-29 and src/agent/api_events.odin:328-330 (the
// status's retry counts down on the working line; "Retrying in %s (attempt %d of %d)",
// i18n.odin:846)
test "center: an announced retry counts down on the working line" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena.allocator(),
        snapshot_json,
        .{},
    );
    try app.timeline.load(arena.allocator(), snapshot);
    app.timeline.turn_status = .running;
    const status =
        \\{"session":"s","type":"status.updated","data":{"busy":true,
        \\"retry":{"attempt":1,"max":10,"delay_ms":2000,"x-ymir/error":"502"}}}
    ;
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), status, .{
        .ignore_unknown_fields = true,
    });
    _ = try app.timeline.apply(arena.allocator(), event);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 30));
    defer t.deinit();
    t.frame_ms = 0;
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(
        u8,
        t.recorded(),
        "Working for 0:00 · Retrying in 0:02 (attempt 1 of 10)",
    ) != null);
}

/// The y of the first text line with `needle` at x `x_min` or more.
fn text_y_from(record: []const u8, needle: []const u8, x_min: f32) !f32 {
    var lines = std.mem.tokenizeScalar(u8, record, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, needle) == null) continue;
        const x_text, const xy = std.mem.cutScalar(u8, line["text ".len..], ',') orelse
            return error.MissingCoordinate;
        if (try std.fmt.parseFloat(f32, x_text) < x_min) continue;
        const y, _ = std.mem.cutScalar(u8, xy, ' ') orelse return error.MissingCoordinate;
        return std.fmt.parseFloat(f32, y);
    }
    return error.MissingLabel;
}

fn text_y(record: []const u8, needle: []const u8) !f32 {
    var lines = std.mem.tokenizeScalar(u8, record, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, needle) == null) continue;
        _, const xy = std.mem.cutScalar(u8, line, ',') orelse return error.MissingCoordinate;
        const y, _ = std.mem.cutScalar(u8, xy, ' ') orelse return error.MissingCoordinate;
        return std.fmt.parseFloat(f32, y);
    }
    return error.MissingLabel;
}

// reference: src/gui/app_tools.odin:208 (the directory tool is "ls"; its row reads "Listed").
// The turn runs: a finished turn folds its work (src/agent/fold.odin:47-62).
test "timeline: pixel rhythm between messages, work rows and headings" {
    const json =
        \\{"session":{"id":"s_beta","status":"running","last_seq":5},"snapshot_seq":5,
        \\"turn":{"id":"t","status":"running"},"items":[
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"Check both files"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"Checking now."}},
        \\{"id":"r","kind":"tool_call","status":"completed","data":{"tool":"read","args":{"path":"a"}}},
        \\{"id":"l","kind":"tool_call","status":"completed","data":{"tool":"ls","args":{"path":"."}}},
        \\{"id":"s","kind":"agent_message","status":"completed","data":{"text":"## Summary\n\nBoth exist.\n\n## Details"}}]}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const bubble = try box_of(ctx, "user_bubble");
    const intro = try text_y(t.recorded(), "\"Checking now.\"");
    const header = try text_y(t.recorded(), "\"Show Work");
    // The open untitled row in the sidebar also reads the first prompt (U5 row_title,
    // src/gui/app_sidebar.odin:329-337): take the bubble's own text, right of the sidebar.
    const prompt = try text_y_from(t.recorded(), "\"Check both files\"", bubble.x);
    try testing.expectEqual(8, prompt - bubble.y);
    try testing.expectEqual(32.5, intro - (bubble.y + bubble.height)); // action line + footer
    // Work icons and labels share a centered row. The recorder uses a 16-point UI face.
    const leading = (ctx.metrics.chat.body_line - t.measure_text(.ui, "Read").height) / 2;
    // paragraph + action line + reply + run lead
    try testing.expectEqual(46, header - leading - intro);
    try t.click(.{ .x = (try box_of(ctx, "timeline")).x + 32, .y = header + 10 });
    _ = try t.settle(ctx, &app);
    const open = try text_y(t.recorded(), "\"Hide Work");
    const read = try text_y(t.recorded(), "\"Read\"");
    const listed = try text_y(t.recorded(), "\"Listed\"");
    const heading = try text_y(t.recorded(), "\"Summary\"");
    const prose = try text_y(t.recorded(), "\"Both exist.\"");
    try testing.expectEqual(header, open);
    try testing.expectEqual(23.5, read - open);
    try testing.expectEqual(23.5, listed - read);
    // run end; no margin above first block
    try testing.expectEqual(31.5, heading - (listed - leading));
    try testing.expectEqual(37.5, prose - heading); // H2 + block margin
    try testing.expectEqual(37.5, try text_y(t.recorded(), "\"Details\"") - prose); // body + 10 + 6
    try testing.expectApproxEqAbs(@as(f32, 196), open - leading, 0.5);
    try testing.expectApproxEqAbs(@as(f32, 274), heading, 0.5);
}

// no reference test: git grep -n "running\b" a0301b53d -- src/i18n/i18n.odin (the fold row has
// no live count; the caption names the running calls in plain words: " · 1 running")
test "timeline: only a visible running tool verb shimmers" {
    const json =
        \\{"snapshot_seq":2,"session":{"id":"s_beta","status":"idle","last_seq":2},"items":[
        \\{"id":"a","kind":"tool_call","status":"running","data":{"tool":"read","args":{"path":"a"}}},
        \\{"id":"b","kind":"tool_call","status":"completed","data":{"tool":"bash","args":{"command":"b"}}}]}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 800 }, 1));
    defer t.deinit();
    t.clock_ms = 1000;
    t.frame_ms = 0;
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), " · 1 running\"") != null);
    const folded = try titan.renderer.run_frame(ctx, &t, &app);
    for (folded.commands) |item| {
        if (item.kind == .custom) try testing.expect(item.kind.custom != .shimmer);
    }
    app.view.toggle_group(0);
    _ = try t.settle(ctx, &app);
    const active = try titan.renderer.run_frame(ctx, &t, &app);
    var overlays: u32 = 0;
    for (active.commands) |item| {
        if (item.kind != .custom or item.kind.custom != .shimmer) continue;
        try testing.expectEqualStrings("Reading", active.bytes(item.kind.custom.shimmer.text));
        overlays += 1;
    }
    try testing.expectEqual(1, overlays);
    try testing.expectEqual(1023, active.wake_at_ms.?);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=tool \"Ran\"") != null);
    ctx.reduce_motion = true;
    _ = try t.settle(ctx, &app);
    const still = try titan.renderer.run_frame(ctx, &t, &app);
    for (still.commands) |item| {
        if (item.kind == .custom) try testing.expect(item.kind.custom != .shimmer);
    }
    try testing.expectEqual(null, still.wake_at_ms);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=tool \"Reading\"") != null);
}

test "timeline: show work fold and script rows" {
    const json =
        \\{"session":{"id":"s_beta","status":"idle","last_seq":4},"snapshot_seq":4,"items":[
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"check the files"}},
        \\{"id":"a","kind":"tool_call","status":"completed","data":{"tool":"read","args":{"path":"src/main.zig"}}},
        \\{"id":"batch","kind":"agent_message","status":"completed","data":{"text":""}},
        \\{"id":"b","kind":"tool_call","status":"completed","data":{"tool":"bash","args":{"command":"ls -la"}}},
        \\{"id":"c","kind":"tool_call","status":"completed","data":{"tool":"codemode","args":{"code":"local a = 1\ntext(a)"}}}]}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const caption = "\"Show Work · 3 tools · ran 1 command\"";
    try testing.expect(std.mem.find(u8, t.recorded(), caption) != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "main.zig") == null);
    const list = try box_of(ctx, "timeline");
    const click: titan.metrics.Point = .{ .x = list.x + 3, .y = list.y + 1.5 };
    try t.click(click);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Hide Work · 3 tools") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "src/main.zig") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Listed") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "icon=eye") != null);
    // reference: src/gui/app_tools.odin:270-276, 422-434 (`ls -la` reads as ls: Search;
    // codemode: Zap, app_tools.odin:154-155)
    try testing.expect(std.mem.find(u8, t.recorded(), "icon=search") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "icon=zap") != null);
    try expect_golden("work_open_cells.txt", t.recorded());
    try t.click(click);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Hide Work") == null);
    app.view.toggle_group(1);
    var pixels: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer pixels.deinit();
    _ = try pixels.settle(ctx, &app);
    const edge = (try box_of(ctx, "timeline")).x;
    for ([_][]const u8{ "\"Hide Work", "\"Read\"", "\"Listed\"" }) |needle| {
        var lines = std.mem.tokenizeScalar(u8, pixels.recorded(), '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "text ")) continue;
            if (std.mem.find(u8, line, needle) == null) continue;
            const x, _ = std.mem.cutScalar(u8, line[5..], ',') orelse
                return error.MissingCoordinate;
            try testing.expectEqual(edge + 28, try std.fmt.parseFloat(f32, x));
            break;
        } else return error.MissingLabel;
    }
}

test "app timeline: messages, a code block, nested tool rows, and Enter opens a call" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot_json, .{ .ignore_unknown_fields = true });
    try app.timeline.load(arena, snapshot);
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden("timeline_cells.txt", t.recorded());

    // Up from the end reaches the notice, then the nested call, then its parent. The parent
    // has a failed call, so it stays out of a group.
    // reference: src/gui/app_compact_live.odin:47-49
    for (0..3) |_| try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 2), app.view.cursor);
    try testing.expect(app.view.open.isSet(2));
    try expect_golden("timeline_open_cells.txt", t.recorded());

    // Enter on a message opens nothing; End follows the end again.
    try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    try t.press_key(.end, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.view.open.isSet(1));
    try testing.expectEqual(@as(?u32, null), app.view.cursor);
}

/// An edit call with two changes (9 diff lines), a failed edit, and a file change with a
/// unified diff.
const diff_snapshot_json =
    \\{"snapshot_seq":4,"session":{"id":"s_beta","status":"idle","last_seq":4},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Rename them"}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"a.zig","edits":[
    \\   {"old":"const a = 1;\nconst b = 2;","new":"const alpha = 1;\nconst beta = 2;"},
    \\   {"old":"fn f() void {}\nfn g() void {}\n",
    \\    "new":"fn first() void {}\nfn second() void {}\nfn third() void {}\n"}]},
    \\   "output":"Edited a.zig (2 changes)","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_3","kind":"tool_call","status":"failed","data":{"tool":"edit",
    \\   "args":{"path":"b.zig","old":"x","new":"y"},
    \\   "error":"old not found","x-ymir/call_id":"c_2"}},
    \\  {"id":"i_4","kind":"file_change","status":"completed","data":{"path":"c.zig","kind":"modify",
    \\   "diff":"--- a/c.zig\n+++ b/c.zig\n@@ -1 +1 @@\n-old\n+new"}}
    \\ ]}
;

/// The frames of the diff snapshot at `frame_metrics`: closed, then Enter on the edit row.
fn diff_frames(
    comptime closed_name: []const u8,
    comptime open_name: []const u8,
    frame_metrics: Metrics,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = diff_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // Expand the work group first. Both frames must show the edit, not its group caption.
    for (0..3) |_| try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "… 1 more line") != null);
    try expect_golden(closed_name, t.recorded());

    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 1), app.view.cursor);
    // no reference test: lesson 127, the sign is its own label in the add color
    // (`git grep -n add_bar a0301b53d -- src/gui` finds no chat sign label)
    try testing.expect(std.mem.find(u8, t.recorded(), "color=success \"+\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"fn third() void {}\"") != null);
    try expect_golden(open_name, t.recorded());
}

test "app timeline: an edit's diff block shows 8 lines and Enter shows all, in cells" {
    try diff_frames("timeline_diff_cells.txt", "timeline_diff_open_cells.txt", .cells(80, 24));
}

test "app timeline: an edit's diff block shows 8 lines and Enter shows all, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 800 }, 1);
    try diff_frames("timeline_diff_pixels.txt", "timeline_diff_open_pixels.txt", frame_metrics);
}

/// A codemode call with a 9-line script, its code spans (a long string and a long comment over
/// two lines each), and the edit call it ran.
const script_snapshot_json =
    \\{"snapshot_seq":3,"session":{"id":"s_beta","status":"idle","last_seq":3},
    \\ "items":[
++ "\n" ++
    "  {\"id\":\"i_1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
    "\"data\":{\"tool\":\"codemode\",\"args\":{\"code\":" ++
    "\"-- rename in two files\\nlocal paths = {\\\"a.zig\\\", 'b.zig'}\\n" ++
    "for i = 1, #paths do\\n  edit{path = paths[i], old = \\\"x\\\", new = [[y\\nz]]}\\n" ++
    "end\\n--[==[ a long\\ncomment ]==] return 0x1F + 2.5e3\\ntext(\\\"done\\\")\\n\"}," ++
    "\"output\":\"done\",\"x-ymir/call_id\":\"c_1\"," ++
    "\"x-ymir/highlight\":[{\"field\":\"args.code\",\"spans\":[" ++
    "[0,22,12],[23,5,1],[37,1,14],[38,7,8],[47,7,8],[54,1,14],[56,3,2],[64,1,10],[74,2,2]," ++
    "[79,4,5],[107,3,8],[118,7,8],[127,3,1],[131,26,12],[158,6,2],[165,4,10],[172,5,10]," ++
    "[178,4,5],[183,6,8]]}]}},\n" ++
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit",
    \\   "args":{"path":"a.zig","old":"x","new":"y\nz"},
    \\   "result":{"path":"a.zig","patch":"@@ -1,1 +1,2 @@\n-x\n+y\n+z\n"},
    \\   "parent":"i_1","x-ymir/call_id":"c_1/1"}}
    \\ ]}
;

fn script_frame(comptime name: []const u8, frame_metrics: Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = script_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    app.view.toggle_group(0);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Hide Work") != null);
    // A closed script says what its calls did; open, it has the whole script.
    try testing.expect(std.mem.find(u8, t.recorded(), "code=keyword") == null);
    app.view.set_open(0, true);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "code=keyword") != null);
    // The footer leaves less room for the script. Follow the turn to see its nested edit.
    app.view.key(&app.timeline, .follow);
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=diff_add") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=diff_remove") != null);
    try expect_golden(name, t.recorded());
}

test "app timeline: a codemode call shows its script in the colors of its code spans and its edit's diff, in cells" {
    try script_frame("timeline_script_cells.txt", .cells(80, 24));
}

test "app timeline: a codemode call shows its script in the colors of its code spans and its edit's diff, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 720 }, 1);
    try script_frame("timeline_script_pixels.txt", frame_metrics);
}

/// A codemode call with two nested patches (the second one cut, one more change omitted) and
/// the nested edit item the patch covers, a direct edit with its patch and the patch's code
/// spans, and an edit with no patch (an older server): its arguments' changes. The script has
/// no code spans: it shows plain.
const patch_snapshot_json =
    \\{"snapshot_seq":5,"session":{"id":"s_beta","status":"idle","last_seq":5},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Change them"}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"codemode",
++ "\n" ++
    "   \"args\":{\"code\":\"edit{path=\\\"a.zig\\\",old=\\\"one\\\",new=\\\"two\\\"}\\n" ++
    "write{path=\\\"b.zig\\\",content=\\\"x\\\"}\"},\n" ++
    \\   "output":"done","x-ymir/call_id":"c_1","result":{"nestedCalls":{"calls":[
    \\    {"id":"c_1/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},
    \\     "details":{"patch":"@@ -1,3 +1,3 @@\n const a = 0;\n-const b = one;\n+const b = two;\n const c = 2;\n"}},
    \\    {"id":"c_1/2","name":"write","status":"ok","arguments":{"path":"b.zig"},
    \\     "details":{"patch":"@@ -0,0 +1,5 @@\n+x1\n+x2\n\\ patch cut: 3 more lines not shown\n"}}],
    \\   "complete":false,"omitted":1}}}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"edit",
    \\   "args":{"path":"a.zig","old":"one","new":"two"},
    \\   "result":{"path":"a.zig","edits":1,"line":2,"patch":"@@ -1,3 +1,3 @@\n const a = 0;\n-const b = one;\n+const b = two;\n const c = 2;\n"},
    \\   "parent":"i_2","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"completed","data":{"tool":"edit",
    \\   "args":{"path":"c.zig","old":"old","new":"new"},
    \\   "output":"Edited c.zig","result":{"path":"c.zig","edits":1,"line":4,"patch":"@@ -3,3 +3,3 @@\n fn f() void {\n-    old();\n+    new();\n }\n"},
    \\   "x-ymir/call_id":"c_2","x-ymir/highlight":[{"field":"result.patch","spans":[
    \\    [17,2,1],[20,1,5],[24,4,4],[36,3,5],[48,3,5]]}]}},
    \\  {"id":"i_5","kind":"tool_call","status":"completed","data":{"tool":"edit",
    \\   "args":{"path":"d.zig","old":"x","new":"y"},
    \\   "output":"Edited d.zig","x-ymir/call_id":"c_3"}}
    \\ ]}
;

fn patch_frame(comptime name: []const u8, frame_metrics: Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = patch_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // The final call uses the argument fallback, so the work group folds it by default.
    app.view.toggle_group(4);
    _ = try t.settle(ctx, &app);
    // no reference test: lesson 127, the sign is its own label in the remove or add color
    // (`git grep -n add_bar a0301b53d -- src/gui` finds no chat sign label)
    try testing.expect(std.mem.find(u8, t.recorded(), "color=danger \"-\"\n") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=text \"x\"\n") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=success \"+\"\n") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "color=text \"y\"\n") != null);
    // no reference test: user 12-01, the sign stands in its own column and the code starts
    // after the Diff panel's text pad of 8 px (diff_body.zig Geometry.text_pad); a context
    // line's code takes the same x (`git grep -n add_bar a0301b53d -- src/gui`: no chat sign)
    if (frame_metrics.unit == .pixel) {
        const signs = [_][]const u8{
            "text 256,240 8x16 role=mono color=danger \"-\"\n",
            "text 272,240 112x16 role=mono color=text \"const b = one;\"\n",
            "text 256,261.5 8x16 role=mono color=success \"+\"\n",
            "text 272,261.5 112x16 role=mono color=text \"const b = two;\"\n",
            "text 272,218.5 96x16 role=mono color=text \"const a = 0;\"\n",
        };
        for (signs) |sign| try testing.expect(std.mem.find(u8, t.recorded(), sign) != null);
    }
    try expect_golden(name, t.recorded());
}

test "app timeline: the patches of a script, of a direct edit, and the fallback, in cells" {
    try patch_frame("timeline_patch_cells.txt", .cells(80, 40));
}

test "app timeline: the patches of a script, of a direct edit, and the fallback, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 880 }, 1);
    try patch_frame("timeline_patch_pixels.txt", frame_metrics);
}

test "app timeline: a closed patch shows its first lines and a count; an open one shows all" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var patch: std.ArrayList(u8) = .empty;
    try patch.appendSlice(arena, "@@ -0,0 +1,29 @@\\n");
    for (0..29) |_| try patch.appendSlice(arena, "+x\\n");
    const json = try std.fmt.allocPrint(arena,
        \\{{"snapshot_seq":1,"session":{{"id":"s","status":"idle","last_seq":1}},"items":[
        \\ {{"id":"i_1","kind":"tool_call","status":"completed","data":{{"tool":"write",
        \\  "args":{{"path":"a"}},"result":{{"patch":"{s}"}}}}}}]}}
    , .{patch.items});
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    var timeline: ymir_client.timeline.Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, snapshot);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    const layout: timeline_view.Layout = .{ .measure = .of(&t), .width = 80, .user_mark = 2 };
    for ([_]bool{ false, true }) |open| {
        view.set_open(0, open);
        try view.build(gpa, &timeline, layout);
        var shown: u32 = 0;
        var hidden: u32 = 0;
        for (view.row_lines(0)) |line| {
            if (line.patch) shown += 1;
            if (line.kind == .more) hidden += line.len;
        }
        // 30 lines: the hunk header and 29 added lines.
        const shown_want: u32 = if (open) 30 else timeline_view.PATCH_LINES_COLLAPSED;
        try testing.expectEqual(shown_want, shown);
        try testing.expectEqual(30 - shown_want, hidden);
    }
}

test "app timeline: each line of a failed message's error shows, in its order" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"agent_message","status":"failed","data":{"text":"",
        \\  "x-ymir/error":"No model is set.\nType /, choose model.\n\nSet YMIR_MODEL."}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    var timeline: ymir_client.timeline.Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, snapshot);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    try view.build(gpa, &timeline, .{ .measure = .of(&t), .width = 80, .user_mark = 2 });
    const extra = timeline.row(0).extra;
    var shown: std.ArrayList([]const u8) = .empty;
    for (view.row_lines(0)) |line| {
        if (line.kind == .failure) try shown.append(arena, extra[line.start..][0..line.len]);
    }
    // The empty line between two parts does not show.
    try testing.expectEqual(@as(usize, 3), shown.items.len);
    try testing.expectEqualStrings("No model is set.", shown.items[0]);
    try testing.expectEqualStrings("Type /, choose model.", shown.items[1]);
    try testing.expectEqualStrings("Set YMIR_MODEL.", shown.items[2]);
}

/// An agent message with each part of the markdown subset.
const markdown_snapshot_json =
    \\{"snapshot_seq":1,"session":{"id":"s_beta","status":"idle","last_seq":1},
    \\ "items":[
    \\  {"id":"i_1","kind":"agent_message","status":"completed","data":{"text":
    \\   "# Plan\n## Steps\n### Notes\n- Run `zig build` **now**\n  * see [the docs](https://ziglang.org)\n2. done\nA `**not bold**` and an open `tick\n```\n# not a heading\n```"}}
    \\ ]}
;

fn markdown_frame(comptime name: []const u8, frame_metrics: Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = markdown_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden(name, t.recorded());
}

test "app timeline: an agent message shows the markdown subset, in cells" {
    try markdown_frame("timeline_markdown_cells.txt", .cells(120, 16));
}

test "app timeline: an agent message shows the markdown subset, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 720 }, 1);
    try markdown_frame("timeline_markdown_pixels.txt", frame_metrics);
}

/// A long user message, and a failed agent reply with a long paragraph, a long word, a long
/// list item, a long code line and a long error.
const wrap_snapshot_json =
    \\{"snapshot_seq":2,"session":{"id":"s_beta","status":"idle","last_seq":2},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Please explain why the timeline cuts long lines at the edge of the pane"}},
    \\  {"id":"i_2","kind":"agent_message","status":"failed","data":{"text":
    \\   "The view gives each line one row, so a **long** line with `inline code` ends at the edge of the pane and the last word is lost.\n- A list item that is long enough to wrap keeps its later lines under its text\nsupercalifragilisticexpialidocious_and_more_letters_than_a_narrow_pane\n```\nconst a_very_long_code_line = call(with, many, arguments, that, do, not, fit, here);\n```",
    \\   "x-ymir/error":"The model stopped: the provider closed the stream before the end of the reply"}}
    \\ ]}
;

/// The body of the reply in `wrap_snapshot_json`, as the model sent it.
const wrap_reply = "The view gives each line one row, so a **long** line with `inline code` " ++
    "ends at the edge of the pane and the last word is lost.\n" ++
    "- A list item that is long enough to wrap keeps its later lines under its text\n" ++
    "supercalifragilisticexpialidocious_and_more_letters_than_a_narrow_pane\n" ++
    "```\n" ++
    "const a_very_long_code_line = call(with, many, arguments, that, do, not, fit, here);\n" ++
    "```";

fn load_wrap_snapshot(app: *App, arena: std.mem.Allocator) !void {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot =
        try std.json.parseFromSliceLeaky(wire.Snapshot, arena, wrap_snapshot_json, options);
    try app.timeline.load(arena, snapshot);
}

/// The lines of the view of `row` with `kind`.
fn count_lines(view: *const timeline_view.View, row: u32, kind: timeline_view.LineKind) u32 {
    var count: u32 = 0;
    for (view.row_lines(row)) |line| {
        if (line.kind == kind) count += 1;
    }
    return count;
}

/// The frame of the wrap snapshot at `wide`, then at `narrow` after a resize: the messages
/// wrap again. Only the cell renderer keeps the code on one line.
fn wrap_frames(
    comptime wide_name: []const u8,
    comptime narrow_name: []const u8,
    wide: Metrics,
    narrow: Metrics,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    try load_wrap_snapshot(&app, arena_state.allocator());
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden(wide_name, t.recorded());
    const wide_text = count_lines(&app.view, 1, .text);
    const wide_code = count_lines(&app.view, 1, .code);
    const wide_user = count_lines(&app.view, 0, .user);

    t.frame_metrics = narrow;
    _ = try t.settle(ctx, &app);
    try expect_golden(narrow_name, t.recorded());
    try testing.expect(count_lines(&app.view, 1, .text) > wide_text);
    try testing.expect(count_lines(&app.view, 0, .user) > wide_user);
    try testing.expect(count_lines(&app.view, 1, .list) > 1);
    try testing.expect(count_lines(&app.view, 1, .failure) > 1);
    _ = wide_code;
    const narrow_code = count_lines(&app.view, 1, .code);
    try testing.expectEqual(1, narrow_code);
    // The last word of the paragraph shows.
    try testing.expect(std.mem.find(u8, t.recorded(), "lost.") != null);
}

// reference: src/gui/app_term.odin:96-118 (term_run: the command typed into the last terminal,
// as if
// Enter was pressed)
test "app timeline: Run on a shell block types its command into a terminal" {
    const json =
        \\{"session":{"id":"s_beta","status":"idle","last_seq":2},"snapshot_seq":2,"items":[
        \\{"id":"a","kind":"agent_message","status":"completed",
        \\ "data":{"text":"```sh\n$ ls -la\nout\n```"}}]}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    app.terminals.available = true;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "markdown_fence");
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "run_fence");
    _ = try t.settle(ctx, &app);
    try t.click((try box_of(ctx, "run_fence")).center());
    _ = try t.settle(ctx, &app);
    const tab = app.terminals.active() orelse return error.NoTerminal;
    try testing.expectEqualStrings("ls -la\r", tab.input.items);
}

fn click_label(t: *Testing, ctx: *Context, app: *App, label: []const u8) !void {
    const frame = try titan.renderer.run_frame(ctx, t, app);
    for (frame.commands) |command| {
        if (command.kind != .text) continue;
        if (!std.mem.eql(u8, frame.bytes(command.kind.text.text), label)) continue;
        try t.click(command.box.center());
        _ = try t.settle(ctx, app);
        return;
    }
    return error.LabelNotShown;
}

// reference: src/gui/app_turn_card.odin:115-120 (a file row: diff_open(turn, path)) and
// src/gui/app_diff.odin:190-199 (diff_open keeps the path to reveal in the turn's diff)
test "app timeline: a turn card file row opens the turn diff at that file" {
    const json =
        \\{"session":{"id":"s_beta","status":"idle","last_seq":2},"snapshot_seq":2,
        \\"turn":{"id":"t1","status":"completed"},"items":[
        \\{"id":"u","kind":"user_message","status":"completed","turn":"t1","data":{"text":"fix"}},
        \\{"id":"e0","kind":"tool_call","status":"completed","turn":"t1","data":{"tool":"edit",
        \\ "args":{"path":"src/a.zig"},"result":{"patch":"@@ -1,2 +1,2 @@\n-a\n+b\n+c\n"}}},
        \\{"id":"e1","kind":"tool_call","status":"completed","turn":"t1","data":{"tool":"edit",
        \\ "args":{"path":"src/b.zig"},"result":{"patch":"@@ -1,2 +1,2 @@\n-a\n+b\n+c\n"}}},
        \\{"id":"a","kind":"agent_message","status":"completed","turn":"t1",
        \\ "data":{"text":"Done."}}]}
    ;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{});
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try click_label(&t, ctx, &app, "src");
    try click_label(&t, ctx, &app, "b.zig");
    try testing.expectEqual(.turn, app.diff.pick);
    try testing.expectEqual(1, app.diff.turn);
    // The turn's recorded files arrive (link.zig `load_recorded`): the row's file opens.
    try app.diff.load_ordered(&.{
        .{ .path = "src/a.zig", .add = 2, .del = 1 },
        .{ .path = "src/b.zig", .add = 2, .del = 1 },
    }, "", "");
    for (app.diff.files[0..2]) |*file| file.open = false;
    app.diff.source = .recorded;
    app.use_recorded_source();
    try testing.expect(app.diff.files[1].open);
    try testing.expect(!app.diff.files[0].open);
    try testing.expectEqual(@as(?u32, 1), app.diff.jump);
    // A second load reveals nothing again.
    app.diff.files[1].open = false;
    app.diff.jump = null;
    app.use_recorded_source();
    try testing.expectEqual(@as(?u32, null), app.diff.jump);
}

test "app timeline: long messages wrap at the width and again after a resize, in cells" {
    const wide = "timeline_wrap_cells.txt";
    const narrow = "timeline_wrap_narrow_cells.txt";
    try wrap_frames(wide, narrow, .cells(80, 40), .cells(44, 40));
}

test "app timeline: long messages wrap at the width and again after a resize, in pixels" {
    const wide: Metrics = .pixels(.{ .width = 808, .height = 800 }, 1);
    const narrow: Metrics = .pixels(.{ .width = 400, .height = 800 }, 1);
    try wrap_frames("timeline_wrap_pixels.txt", "timeline_wrap_narrow_pixels.txt", wide, narrow);
}

test "app timeline: c copies a wrapped reply as the model sent it, without the breaks" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    try load_wrap_snapshot(&app, arena_state.allocator());
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(44, 40));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.press_key(.up, .{});
    try t.type_char('c');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 1), app.view.cursor);
    try testing.expect(count_lines(&app.view, 1, .text) > 2);
    // The testing renderer keeps the start of a copy: the wrapped paragraph and more.
    const copied = t.clipboard_text();
    try testing.expect(copied.len > std.mem.findScalar(u8, wrap_reply, '\n').? + 1);
    try testing.expectStringStartsWith(wrap_reply, copied);
}

/// The wrapped pieces of `row`'s lines of `kind`, joined by `|`.
fn pieces_of(
    out: *std.Io.Writer,
    view: *const timeline_view.View,
    timeline: *const ymir_client.timeline.Timeline,
    row: u32,
    kind: timeline_view.LineKind,
) !void {
    for (view.row_lines(row)) |line| {
        if (line.kind != kind) continue;
        if (line.continued) try out.writeByte('|');
        const body = timeline.row(row).body;
        try out.writeAll(body[line.start..][0..line.len][line.piece_start..line.piece_end]);
    }
}

test "app timeline: a streamed reply wraps again; a width change wraps it again" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: ymir_client.timeline.Timeline = .init(gpa);
    defer timeline.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"agent_message","status":"running","data":{"text":"one two three"}}]}
    ;
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    var layout: timeline_view.Layout = .{ .measure = .of(&t), .width = 9, .user_mark = 2 };
    try view.build(gpa, &timeline, layout);
    var joined: std.Io.Writer.Allocating = .init(gpa);
    defer joined.deinit();
    try pieces_of(&joined.writer, &view, &timeline, 0, .text);
    try testing.expectEqualStrings("one two|three", joined.written());

    const delta =
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":13,"text":" four five"}}
    ;
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena, delta, options);
    try testing.expectEqual(.applied, try timeline.apply(arena, event));
    try view.build(gpa, &timeline, layout);
    joined.clearRetainingCapacity();
    try pieces_of(&joined.writer, &view, &timeline, 0, .text);
    try testing.expectEqualStrings("one two|three|four five", joined.written());
    // The last row wrapped again in its own place: no stale lines.
    try testing.expectEqual(0, view.stale);
    try testing.expectEqual(3, view.cached.items.len);

    layout.width = 14;
    try view.build(gpa, &timeline, layout);
    joined.clearRetainingCapacity();
    try pieces_of(&joined.writer, &view, &timeline, 0, .text);
    try testing.expectEqualStrings("one two three|four five", joined.written());
}

/// A cell measure with wide characters: a CJK ideograph takes two cells, a combining mark
/// none.
const WideMeasure = struct {
    calls: u32 = 0,

    pub fn measure_text(
        measure: *WideMeasure,
        _: titan.metrics.TextRole,
        bytes: []const u8,
    ) titan.metrics.Size {
        measure.calls += 1;
        var cells: f32 = 0;
        var view = std.unicode.Utf8View.initUnchecked(bytes);
        var codepoints = view.iterator();
        while (codepoints.nextCodepoint()) |codepoint| {
            if (codepoint >= 0x300 and codepoint <= 0x36f) continue;
            cells += if (codepoint >= 0x4e00 and codepoint <= 0x9fff) 2 else 1;
        }
        return .{ .width = cells, .height = 1 };
    }
};

test "app timeline: wide characters, combining marks and a long word wrap at a cell" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: ymir_client.timeline.Timeline = .init(gpa);
    defer timeline.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"中文字符中文字符 cafe\u0301s abcdefghijkl"}}]}
    ;
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var measure: WideMeasure = .{};
    // 10 cells, 2 for the mark of a user line: 8 for the text. A word wider than that fills
    // the rest of its line first.
    const layout: timeline_view.Layout = .{ .measure = .of(&measure), .width = 10, .user_mark = 2 };
    try view.build(gpa, &timeline, layout);
    var joined: std.Io.Writer.Allocating = .init(gpa);
    defer joined.deinit();
    try pieces_of(&joined.writer, &view, &timeline, 0, .user);
    try testing.expectEqualStrings("中文字符|中文字符|cafe\u{301}s ab|cdefghij|kl", joined.written());
    // A second frame at the same width measures nothing again.
    const calls = measure.calls;
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(calls, measure.calls);
}

/// The app frame with the right pane's files: four files, 238 added lines.
fn diff_app(app: *App) !void {
    try frame_app(app);
    try app.diff.load_ordered(&.{
        .{ .path = "ui/app/diff_view.zig", .add = 142 },
        .{ .path = "ui/app/toasts.zig", .add = 61 },
        .{ .path = "docs/gui-parity.md", .add = 23 },
        .{ .path = "build.zig", .add = 12 },
    }, "main", "main");
}

const sample_patch = "@@ -1,2 +1,2 @@\n top\n-\told\n+\tnew\n";

fn with_hunks(app: *App) !void {
    try app.diff.load_ordered(&.{
        .{ .path = "src/x.lua", .add = 1, .del = 1, .patch = sample_patch, .spans = &.{.{
            .start = sample_patch.len - 4,
            .len = 3,
            .role = .keyword,
        }} },
        .{ .path = "notes.txt", .add = 1, .patch = "--- /dev/null\n@@ -0,0 +1 @@\n+Note\n" },
    }, "feat", "main");
}

fn surface_color(
    ctx: *const Context,
    frame: *const titan.command.Frame,
    tag: []const u8,
) !titan.command.Rgba {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .rectangle) continue;
        const data = frame.user_data(cmd) orelse continue;
        if (data.id == id) return cmd.kind.rectangle.color;
    }
    return error.MissingFill;
}

/// The panel body spans the full card width below its tabs.
fn panel_color(
    ctx: *const Context,
    frame: *const titan.command.Frame,
    tag: []const u8,
) !titan.command.Rgba {
    const pane = try box_of(ctx, tag);
    for (frame.commands) |*cmd| {
        if (cmd.kind != .rectangle) continue;
        if (cmd.box.x != pane.x or cmd.box.width != pane.width) continue;
        if (cmd.box.y + cmd.box.height == pane.y + pane.height) {
            return cmd.kind.rectangle.color;
        }
    }
    return error.MissingFill;
}

fn surface_value(color: titan.command.Rgba) u32 {
    return (@as(u32, color.r) << 24) |
        (@as(u32, color.g) << 16) |
        (@as(u32, color.b) << 8) |
        color.a;
}

// no reference test: the title_bar, tab_bar, tab_active and input roles are user decisions
// (lessons 166 and 170, docs/lessons/decisions/), not reference behavior.
test "app pixel surfaces: title, editor, bubble, code and Diff in each window theme" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena.allocator(),
        snapshot_json,
        .{},
    );
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    var record: std.Io.Writer.Allocating = .init(gpa);
    defer record.deinit();
    try record.writer.writeAll(
        "theme chat diff diff_header title composer sidebar_search bubble code settings_search\n",
    );
    const themes = titan.themes;
    for (std.enums.values(themes.ThemeId)) |id| {
        if (!themes.listed(id, .window)) continue;
        const name = themes.id_name(id);
        app.take_setting(.{ .key = "theme", .value = .{ .string = name } });
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const chat = try panel_color(ctx, &frame, "center_card");
        const diff = try panel_color(ctx, &frame, "diff_view");
        const title = try surface_color(ctx, &frame, "title");
        const prompt = try surface_color(ctx, &frame, "prompt_card");
        const search = try surface_color(ctx, &frame, "side_search");
        const bubble = try surface_color(ctx, &frame, "user_bubble");
        const code = try surface_color(ctx, &frame, "markdown_fence");
        const file = try surface_color(ctx, &frame, "file_0");
        errdefer std.debug.print("theme {s}\n", .{name});
        try testing.expectEqual(chat, diff);
        try testing.expectEqual(chat, file);
        try testing.expectEqual(bubble, title);
        try testing.expectEqual(bubble, code);
        try testing.expectEqual(bubble, search);
        // The prompt card takes the input fill (prototype 126d2268: Zed editor.background).
        try testing.expectEqual(ctx.options.theme.rgba(.input), prompt);
        try testing.expect(!std.meta.eql(chat, bubble));
        app.settings_window.open();
        _ = try t.settle(ctx, &app);
        const settings_frame = try titan.renderer.run_frame(ctx, &t, &app);
        const settings_search = try surface_color(ctx, &settings_frame, "settings_search");
        try testing.expectEqual(bubble, settings_search);
        app.settings_window.shown = false;
        try record.writer.print(
            "{s} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n",
            .{
                name,
                surface_value(chat),
                surface_value(diff),
                surface_value(file),
                surface_value(title),
                surface_value(prompt),
                surface_value(search),
                surface_value(bubble),
                surface_value(code),
                surface_value(settings_search),
            },
        );
    }
    try expect_golden("surfaces_pixels.txt", record.written());
}

test "app Diff: the file header hover overlays only a 3 px stripe at alpha 61" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const file = try box_of(ctx, "file_0");
    try t.move_to(ctx, "file_0");
    _ = try t.settle(ctx, &app);
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    var expected = ctx.options.theme.rgba(.text);
    expected.a = 61;
    var count: u32 = 0;
    for (frame.commands) |cmd| {
        if (cmd.kind != .rectangle or !std.meta.eql(cmd.kind.rectangle.color, expected)) continue;
        try testing.expectEqual(titan.metrics.Rect{
            .x = file.x,
            .y = file.y,
            .width = 3,
            .height = file.height,
        }, cmd.box);
        count += 1;
    }
    try testing.expectEqual(1, count);
    const panel = try panel_color(ctx, &frame, "diff_view");
    try testing.expectEqual(panel, try surface_color(ctx, &frame, "file_0"));
}

fn record_diff_row(
    writer: *std.Io.Writer,
    frame: *const titan.command.Frame,
    row: titan.metrics.Rect,
) !void {
    for (frame.commands) |command| {
        if (command.kind != .rectangle) continue;
        const box = command.box;
        if (box.y != row.y or box.height != row.height or box.x < row.x) continue;
        if (box.x + box.width > row.x + row.width) continue;
        try writer.print(" {d}+{d}={x:0>8}", .{
            box.x - row.x, box.width, surface_value(command.kind.rectangle.color),
        });
    }
    try writer.writeByte('\n');
}

fn expect_diff_ink(
    frame: *const titan.command.Frame,
    row: titan.metrics.Rect,
    bytes: []const u8,
    color: titan.command.Rgba,
    code: titan.command.CodeRole,
) !void {
    for (frame.commands) |*command| {
        if (command.box.x < row.x or command.box.y < row.y) continue;
        if (command.box.x >= row.x + row.width) continue;
        if (command.box.y >= row.y + row.height) continue;
        const ink = switch (command.kind) {
            .text => |ink| ink,
            else => continue,
        };
        if (!std.mem.eql(u8, bytes, std.mem.trimStart(u8, frame.bytes(ink.text), " "))) continue;
        try testing.expectEqual(code, frame.user_data(command).?.code);
        try testing.expectEqual(color, ink.color);
        return;
    }
    return error.MissingDiffInk;
}

test "app Diff pixels: one change tint under the gutter divider" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    var record: std.Io.Writer.Allocating = .init(gpa);
    defer record.deinit();
    for ([_][]const u8{ "targino", "catppuccin_mocha", "github_light" }) |name| {
        app.take_setting(.{ .key = "theme", .value = .{ .string = name } });
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const panel = try panel_color(ctx, &frame, "diff_view");
        try testing.expectEqual(ctx.options.theme.rgba(.surface), panel);
        try record.writer.print("{s} surface={x:0>8}\n", .{ name, surface_value(panel) });
        const tags = [_][]const u8{ "diff_line_0", "diff_line_1", "diff_line_2" };
        const kinds = [_][]const u8{ "context", "remove", "add" };
        const theme = &ctx.options.theme;
        const context_ink = if (std.mem.eql(u8, name, "targino"))
            titan.command.Rgba{ .r = 0x49, .g = 0x34, .b = 0x41, .a = 255 }
        else
            theme.rgba(.faint_text);
        const numbers = [_][]const u8{ "1", "2", "2" };
        // Targino takes its Zed hunk inks (lesson 143); the other themes keep danger and success.
        const inks = [_]titan.command.Rgba{
            context_ink,
            theme.diff_remove_ink orelse theme.rgba(.danger),
            theme.diff_add_ink orelse theme.rgba(.success),
        };
        var previous_end: ?f32 = null;
        for (tags, kinds, numbers, inks) |tag, kind, number, ink| {
            const row = try box_of(ctx, tag);
            if (previous_end) |end| try testing.expectEqual(end, row.y);
            previous_end = row.y + row.height;
            try expect_diff_ink(&frame, row, number, ink, .none);
            try record.writer.writeAll(kind);
            try record_diff_row(&record.writer, &frame, row);
        }
        const added = try box_of(ctx, tags[2]);
        try expect_diff_ink(&frame, added, "new", theme.code.get(.keyword), .keyword);
    }
    try expect_golden("diff_open_pixels.txt", record.written());
}

// reference: src/gui/app_diff.odin:1067-1073 (draw_row, a Gap row), src/i18n/i18n.odin:1586
test "app Diff gap shows its unmodified line count at the code column" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try app.diff.load_ordered(&.{.{
        .path = "a.txt",
        .add = 2,
        .del = 1,
        .patch = "--- a.txt\n+++ a.txt\n@@ -3,3 +3,3 @@\n c\n-old\n+new\n d\n" ++
            "@@ -20,2 +20,3 @@\n x\n+y\n z\n",
    }}, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    const theme = &ctx.options.theme;
    const labels = [_][]const u8{ "2 unmodified lines", "14 unmodified lines" };
    const gaps = [_][]const u8{ "diff_line_0", "diff_line_5" };
    const codes = [_][]const u8{ "c", "x" };
    for (labels, gaps, codes) |label, tag, code_text| {
        const gap = try box_of(ctx, tag);
        try testing.expectEqual(theme.rgba(.code), try surface_color(ctx, &frame, tag));
        var code_x: ?f32 = null;
        var label_x: ?f32 = null;
        for (frame.commands) |command| switch (command.kind) {
            .text => |ink| {
                const bytes = frame.bytes(ink.text);
                if (std.mem.eql(u8, code_text, bytes) and code_x == null) {
                    code_x = command.box.x;
                }
                if (!std.mem.eql(u8, label, bytes)) continue;
                try testing.expectEqual(theme.rgba(.faint_text), ink.color);
                try testing.expect(command.box.y >= gap.y);
                try testing.expect(command.box.y + command.box.height <= gap.y + gap.height);
                label_x = command.box.x;
            },
            else => {},
        };
        for (frame.commands) |command| switch (command.kind) {
            .text => |ink| {
                const inside = command.box.y >= gap.y and command.box.y < gap.y + gap.height;
                try testing.expect(!inside or !std.mem.eql(u8, "⋯", frame.bytes(ink.text)));
            },
            else => {},
        };
        try testing.expectEqual(
            code_x orelse return error.MissingCode,
            label_x orelse return error.MissingLabel,
        );
    }
}

// The fixture is two recorded parts: a hunk gap now shows its line count
// (src/gui/app_diff.odin:1073), and only the border between two parts keeps gap 0.
// reference: src/gui/app_diff.odin:1072 (the gap row's label)
test "app Diff gap centers three dots above the bottom border in each theme" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try app.diff.load_ordered(&.{.{
        .path = "notes.txt",
        .add = 3,
        .del = 1,
        .parts = &.{
            .{ .text = "+First\n+Second" },
            .{ .text = "@@ -2 +2 @@\n-Second\n+Again" },
        },
    }}, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    for ([_][]const u8{ "targino", "catppuccin_mocha", "github_light" }) |name| {
        app.take_setting(.{ .key = "theme", .value = .{ .string = name } });
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const gap = try box_of(ctx, "diff_line_2");
        const theme = &ctx.options.theme;
        const fill = try surface_color(ctx, &frame, "diff_line_2");
        try testing.expectEqual(theme.rgba(.code), fill);
        const rule_height: f32 = @floatFromInt(ctx.metrics.border(.thin));
        const rule_y = gap.y + gap.height - rule_height;
        var ink_count: u32 = 0;
        var rule_count: u32 = 0;
        for (frame.commands) |command| switch (command.kind) {
            .text => |ink| {
                if (command.box.y < gap.y or command.box.y >= rule_y) continue;
                if (!std.mem.eql(u8, "⋯", frame.bytes(ink.text))) continue;
                try testing.expectEqual(theme.rgba(.faint_text), ink.color);
                try testing.expect(!std.meta.eql(fill, ink.color));
                try testing.expectApproxEqAbs(gap.center().x, command.box.center().x, 0.5);
                try testing.expect(command.box.y >= gap.y);
                try testing.expect(command.box.y + command.box.height <= rule_y);
                ink_count += 1;
            },
            .rectangle => |rect| {
                if (command.box.y != rule_y or command.box.x != gap.x) continue;
                try testing.expectEqual(gap.width, command.box.width);
                try testing.expectEqual(rule_height, command.box.height);
                try testing.expectEqual(theme.rgba(.border), rect.color);
                rule_count += 1;
            },
            else => {},
        };
        try testing.expectEqual(1, ink_count);
        try testing.expectEqual(1, rule_count);
        try testing.expectEqual(gap.y + gap.height, (try box_of(ctx, "diff_line_3")).y);
    }
}

/// Hover a toolbar control for the tooltip delay and give its tooltip text.
fn toolbar_tip(t: *Testing, ctx: *Context, app: *App, tag: []const u8) ![]const u8 {
    try t.move_to(ctx, tag);
    _ = try t.settle(ctx, app);
    t.clock_ms += 500;
    _ = try t.settle(ctx, app);
    const tip = ctx.tooltip_request orelse return error.MissingTooltip;
    try testing.expect(tip.owner == ctx.find_tag(tag).?);
    return ctx.event_text(tip.text);
}

// reference: src/gui/app_panel.odin:346 (toolbar_items) and :405 (toolbar_views); the texts are
// the EN strings of src/i18n/i18n.odin:1525-1555 (diff_refresh, diff_collapse_all, ...).
test "app Diff toolbar: each control shows the reference tooltip for its state" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("Refresh diff", try toolbar_tip(&t, ctx, &app, "refresh"));
    try testing.expectEqualStrings("Net Git changes for all visible files in this source, " ++
        "not just the selected file. Hidden test files are excluded. Transcript edit totals " ++
        "can count repeated edits and omit command-produced changes.", try toolbar_tip(
        &t,
        ctx,
        &app,
        "diff_counts",
    ));
    try testing.expectEqualStrings("Collapse all files", try toolbar_tip(&t, ctx, &app, "all"));
    try testing.expectEqualStrings("Stacked view", try toolbar_tip(&t, ctx, &app, "stacked"));
    try testing.expectEqualStrings("Split view", try toolbar_tip(&t, ctx, &app, "split"));
    const wrap = try toolbar_tip(&t, ctx, &app, "wrap");
    try testing.expectEqualStrings("Disable line wrapping", wrap);
    const ws = try toolbar_tip(&t, ctx, &app, "ws");
    try testing.expectEqualStrings("Show whitespace changes", ws);
    try testing.expectEqualStrings("Show file tree", try toolbar_tip(&t, ctx, &app, "tree"));
    app.diff.wrap = false;
    app.diff.tree = true;
    app.diff.whitespace = true;
    for (app.diff.files[0..app.diff.count]) |*file| file.open = false;
    ctx.refresh(@src());
    const wrap_off = try toolbar_tip(&t, ctx, &app, "wrap");
    try testing.expectEqualStrings("Enable line wrapping", wrap_off);
    const ws_off = try toolbar_tip(&t, ctx, &app, "ws");
    try testing.expectEqualStrings("Hide whitespace changes", ws_off);
    try testing.expectEqualStrings("Hide file tree", try toolbar_tip(&t, ctx, &app, "tree"));
    try testing.expectEqualStrings("Expand all files", try toolbar_tip(&t, ctx, &app, "all"));
    app.diff.pick = .all;
    ctx.refresh(@src());
    try testing.expectEqualStrings("Hiding whitespace works on the Branch source only " ++
        "(staging needs exact patches)", try toolbar_tip(&t, ctx, &app, "ws"));
    try testing.expectEqualStrings("Exact recorded edit/write patches only, not all worktree " ++
        "changes. Repeated edits count again. Shell commands and missing patches are not " ++
        "included.", try toolbar_tip(&t, ctx, &app, "source"));
}

// reference: src/gui/app_panel.odin:563 (tree_layout: "Files", a spacer, the count) and :674
// (tree_line_counts: "+A -D" in the mono small font, dim).
test "app Diff tree: the header and the line counts of each file" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    app.diff.tree = true;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const record = t.recorded();
    for ([_][]const u8{
        "color=strong \"Files\"",
        "role=small color=faint_text \"4\"",
        "\"+142 -0\"",
        "\"+12 -0\"",
    }) |part| {
        if (std.mem.find(u8, record, part) == null) {
            std.debug.print("missing {s}\n", .{part});
            return error.MissingTreeText;
        }
    }
}

// reference: src/gui/app_panel.odin:591 (draw_tree: a file row sets the reveal, and the list
// scrolls to its section).
test "app Diff tree: a click on a file scrolls the list to its section" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    var inputs: [12]@import("../pages/diff/diff_view.zig").FileInput = undefined;
    var names: [12][8]u8 = undefined;
    for (&inputs, &names, 0..) |*input, *name, i| {
        const path = std.mem.print(name, "f{d:0>2}.txt", .{i}) catch unreachable;
        input.* = .{ .path = path, .add = 8, .patch = "@@ -0,0 +1,8 @@\n" ++
            "+a\n+b\n+c\n+d\n+e\n+f\n+g\n+h\n" };
    }
    try app.diff.load_ordered(&inputs, "feat", "main");
    app.diff.tree = true;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(150, 14));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("file_0") != null);
    try testing.expectEqual(0, app.diff.body.first);
    try t.click_tag(ctx, "tree_1");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("file_1") != null);
    try testing.expect(ctx.find_tag("file_0") == null);
    // A far jump: the list draws the section of file 10 in one frame.
    try t.click_tag(ctx, "tree_10");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("file_10") != null);
    try testing.expect(ctx.find_tag("file_1") == null);
}

fn expect_recorded(t: *Testing, text: []const u8, shown: bool) !void {
    try testing.expectEqual(shown, std.mem.find(u8, t.recorded(), text) != null);
}

// no reference test: git grep "find_" in src/gui/*_test.odin at a0301b53d finds only tfind_sync;
// the bar follows src/gui/app_diff_find.odin:116 (find_bar) and :134 (find_box), strings from
// src/i18n/i18n.odin:1564-1569.
test "app Diff find: Cmd+F in the pane finds in every file; Enter steps and the list follows" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    var inputs: [12]@import("../pages/diff/diff_view.zig").FileInput = undefined;
    var names: [12][8]u8 = undefined;
    for (&inputs, &names, 0..) |*input, *name, i| {
        const path = std.mem.print(name, "f{d:0>2}.txt", .{i}) catch unreachable;
        input.* = .{ .path = path, .add = 8, .patch = "@@ -0,0 +1,8 @@\n" ++
            "+a\n+b\n+c\n+d\n+e\n+f\n+g\n+h\n" };
    }
    try app.diff.load_ordered(&inputs, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 500 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    app.focus = .diff_view;
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'f', .mods = .{ .super = true } } });
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("diff_find") != null);
    try expect_recorded(&t, "\"Find in changes\"", true);
    try t.write_text("C");
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "\"1 of 12\"", true);
    try expect_recorded(&t, "color=text_selection", true);
    try testing.expect(ctx.find_tag("file_0") != null);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "\"2 of 12\"", true);
    try testing.expect(ctx.find_tag("file_1") != null);
    try testing.expect(ctx.find_tag("file_0") == null);
    try t.press_key(.up, .{});
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "\"1 of 12\"", true);
    try t.press_key(.enter, .{ .shift = true });
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "\"12 of 12\"", true);
    try testing.expect(ctx.find_tag("file_11") != null);
    try t.write_text("z");
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "\"No results\"", true);
    try expect_recorded(&t, "color=danger \"No results\"", true);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("diff_find") == null);
}

// no reference test: git grep "spin" in src/gui/*_test.odin at a0301b53d finds no toolbar test;
// the row follows src/gui/app_panel.odin:387 (Refresh spins while loading).
test "app Diff toolbar: Refresh spins while the diff load waits" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const inputs = [_]@import("../pages/diff/diff_view.zig").FileInput{.{
        .path = "a.txt",
        .add = 1,
        .patch = "@@ -0,0 +1 @@\n+a\n",
    }};
    try app.diff.load_ordered(&inputs, "feat", "main");
    for ([_]Metrics{ .cells(150, 20), .pixels(.{ .width = 1400, .height = 500 }, 1) }) |metrics| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        app.diff_pending = true;
        _ = try t.settle(ctx, &app);
        try expect_recorded(&t, "icon=loader_circle", true);
        try expect_recorded(&t, "icon=refresh", false);
        app.diff_pending = false;
        ctx.refresh(@src());
        _ = try t.settle(ctx, &app);
        try expect_recorded(&t, "icon=loader_circle", false);
        try expect_recorded(&t, "icon=refresh", true);
    }
}

// reference: src/gui/app_panel.odin:236-246 (the empty text follows the tab: only the
// recorded source says src/i18n/i18n.odin:1537 "No recorded patches.")
test "app Diff: a Git source that loads does not say No recorded patches" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    app.set_project_root("/work/p");
    try testing.expectEqual(@import("../pages/diff/diff_view.zig").Pick.changes, app.diff.pick);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    app.diff_pending = true;
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "icon=loader_circle", true);
    try expect_recorded(&t, "\"No recorded patches.\"", false);
}

test "app Diff toolbar: back in a project or worktree root, Git answer shows at once" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const FileInput = @import("../pages/diff/diff_view.zig").FileInput;
    const a = [_]FileInput{.{ .path = "a.txt", .add = 1, .patch = "@@ -0,0 +1 @@\n+a\n" }};
    const b = [_]FileInput{.{ .path = "b.txt", .add = 1, .patch = "@@ -0,0 +1 @@\n+b\n" }};
    app.diff.pick = .changes;
    app.set_project_root("/p");
    app.take_diff(&a);
    app.set_project_root("/q");
    app.take_diff(&b);
    try testing.expectEqualStrings("b.txt", app.diff.path(0));
    app.set_project_root("/p");
    app.take_diff(&b);
    try testing.expectEqualStrings("b.txt", app.diff.path(0));
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 500 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_recorded(&t, "\"Changed\"", false);
}

// no reference test: the DF1 repro (12 files of 8 lines, one frame, then a jump to file 10);
// grep "test" in src/gui/app_diff.odin and app_panel.odin at a0301b53d finds no list test.
test "app Diff list: a far jump after the first frame draws the file's section" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    var inputs: [12]@import("../pages/diff/diff_view.zig").FileInput = undefined;
    var names: [12][8]u8 = undefined;
    for (&inputs, &names, 0..) |*input, *name, i| {
        const path = std.mem.print(name, "f{d:0>2}.txt", .{i}) catch unreachable;
        input.* = .{ .path = path, .add = 8, .patch = "@@ -0,0 +1,8 @@\n" ++
            "+a\n+b\n+c\n+d\n+e\n+f\n+g\n+h\n" };
    }
    try app.diff.load_ordered(&inputs, "feat", "main");
    app.diff.tree = true;
    const sizes = [_]titan.Metrics{
        .cells(150, 40),
        .pixels(.{ .width = 1400, .height = 900 }, 1),
    };
    for (sizes) |metrics| {
        app.diff.body.first = 0;
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        try testing.expect(ctx.find_tag("file_0") != null);
        try t.click_tag(ctx, "tree_10");
        _ = try t.settle(ctx, &app);
        try testing.expect(ctx.find_tag("file_10") != null);
        try testing.expect(ctx.find_tag("file_0") == null);
    }
}

// no reference test: src/gui/app_diff_refresh_test.odin counts no drawn rows; the reference
// draws only the sections from first_visible on (src/gui/app_diff.odin:798-804).
test "app Diff list: a tall diff in a small view lays out only the visible rows" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const names = [_][]const u8{ "a.txt", "b.txt", "c.txt" };
    var patches: [names.len]std.Io.Writer.Allocating = undefined;
    for (&patches) |*p| p.* = .init(gpa);
    defer for (&patches) |*p| p.deinit();
    var inputs: [names.len]@import("../pages/diff/diff_view.zig").FileInput = undefined;
    for (&patches, &inputs, names) |*p, *input, name| {
        try p.writer.writeAll("@@ -0,0 +1,1000 @@\n");
        for (0..1000) |_| try p.writer.writeAll("+row\n");
        input.* = .{ .path = name, .add = 1000, .patch = p.written() };
    }
    try app.diff.load_ordered(&inputs, "feat", "main");
    for (app.diff.files[0..names.len]) |*file| file.open = true;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("file_0") != null);
    try testing.expect(app.diff.body.count > 0);
    // 900 px at a 19.5 px pitch holds 46 rows: the frame lays out no row past the view.
    try testing.expect(app.diff.body.count <= 47);
}

// no reference test: the reference bar is DIFF_BAR :: 3 (src/gui/app_diff.odin:28); lesson 127
// (docs/lessons/decision/gui-diff-colors-light-red-green-tint-solid-sign-bar-syntax-c.md)
// makes it 2 px in the chat and the panel. The code keeps its x.
test "app Diff pixels: a changed line has a 2 px sign bar and the code does not move" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    const theme = &ctx.options.theme;
    const rows = [_][]const u8{ "diff_line_1", "diff_line_2" };
    // The default theme Targino takes its Zed hunk inks for the bar (lesson 143).
    const inks = [_]titan.command.Rgba{
        theme.diff_remove_ink orelse theme.rgba(.danger),
        theme.diff_add_ink orelse theme.rgba(.success),
    };
    for (rows, inks) |tag, ink| {
        const row = try box_of(ctx, tag);
        var bar: ?titan.metrics.Rect = null;
        for (frame.commands) |command| switch (command.kind) {
            .rectangle => |rect| {
                if (command.box.x != row.x or command.box.y != row.y) continue;
                if (std.meta.eql(rect.color, ink)) bar = command.box;
            },
            else => {},
        };
        const found = bar orelse return error.MissingBar;
        try testing.expectEqual(2, found.width);
        try testing.expectEqual(row.height, found.height);
    }
    try testing.expectEqual(3 + 8 + 8 + 8 + 2 + 8, app.diff.body.hits[0].text_x);
}

// no reference test: the selection colour is Targino's Visual background, not a0301b53d's
test "app right pane: mono geometry, semantic colors and stable disclosure" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const head = try box_of(ctx, "file_0");
    const row = try box_of(ctx, "diff_line_0");
    // One mono line, then the next. The text follows the bar, number cell and rule.
    try testing.expectEqual(head.y + 32, row.y);
    try testing.expectEqual(19.5, row.height);
    try testing.expectEqual(row.y + 19.5, (try box_of(ctx, "diff_line_1")).y);
    try testing.expectEqual(3 + 8 + 8 + 8 + 2 + 8, app.diff.body.hits[0].text_x);
    const record = t.recorded();
    for ([_][]const u8{
        "color=diff_add radius=none tag=diff_line_2",
        "color=diff_remove radius=none tag=diff_line_1",
        "role=mono color=text \"top\"",
        "role=ui color=success \"notes.txt\"",
        "code=keyword",
        "role=mono color=success \"+2\"",
        "role=mono color=danger \"-1\"",
    }) |part| try testing.expect(std.mem.find(u8, record, part) != null);
    const next = try box_of(ctx, "file_1");
    try testing.expectEqual(row.y + 3 * 19.5, next.y);
    try t.click_tag(ctx, "file_0");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("diff_line_0") == null);
    try testing.expectEqual(head, try box_of(ctx, "file_0"));
    try testing.expectEqual(row.y, (try box_of(ctx, "file_1")).y);
    try t.click_tag(ctx, "file_0");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(next, try box_of(ctx, "file_1"));
    // Start in the gutter. Copy source bytes, including the tab, but no sign or number.
    const from = titan.event.Point{ .x = row.x + 3, .y = row.y + 20 };
    const to = titan.event.Point{ .x = from.x, .y = from.y + 19.5 };
    try t.push(.{ .mouse = .{ .action = .press, .button = .left, .position = from } });
    try t.push(.{ .motion = .{ .position = to, .button = .left } });
    try t.push(.{ .mouse = .{ .action = .release, .button = .left, .position = to } });
    _ = try t.settle(ctx, &app);
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'c', .mods = .{ .super = true } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("\told\n\tnew", t.clipboard_text());
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    // Targino's Visual background (SH b023ad15, targino.nvim init.lua:77).
    const selection = comptime titan.themes.hex("#2d1524");
    try testing.expectEqual(selection, try surface_color(ctx, &frame, "diff_line_1"));
    try testing.expectEqual(selection, try surface_color(ctx, &frame, "diff_line_2"));
    // The numbers take the line's fill: no second box with its own color under them.
    const old_gutter = comptime titan.themes.hex("#3c2e3c");
    const selected_top = row.y + row.height;
    const selected_bottom = row.y + 3 * row.height;
    var fills: u32 = 0;
    for (frame.commands) |command| {
        if (command.kind != .rectangle) continue;
        try testing.expect(!std.meta.eql(old_gutter, command.kind.rectangle.color));
        const box = command.box;
        if (box.x != row.x or box.height != row.height or box.width <= 2) continue;
        if (box.y < selected_top or box.y >= selected_bottom) continue;
        try testing.expectEqual(selection, command.kind.rectangle.color);
        fills += 1;
    }
    try testing.expectEqual(2, fills);
}

// no reference test: user decision 12-02 (lane DG). A selected line has one fill under its
// numbers and its code; Targino drew #3c2e3c under the numbers and #2d1524 under the code.
test "app Diff pixels: a selected line has one fill under the numbers and the code in each theme" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const first = try box_of(ctx, "diff_line_0");
    const from = titan.event.Point{ .x = first.x + 3, .y = first.y + 20 };
    const to = titan.event.Point{ .x = from.x, .y = from.y + 19.5 };
    try t.push(.{ .mouse = .{ .action = .press, .button = .left, .position = from } });
    try t.push(.{ .motion = .{ .position = to, .button = .left } });
    try t.push(.{ .mouse = .{ .action = .release, .button = .left, .position = to } });
    _ = try t.settle(ctx, &app);
    const selected = app.diff.body.selection orelse return error.MissingSelection;
    try testing.expect(selected.lines);
    var themes_seen: u32 = 0;
    for (std.enums.values(titan.themes.ThemeId)) |id| {
        if (!titan.themes.listed(id, .window)) continue;
        errdefer std.debug.print("theme {t}\n", .{id});
        app.take_setting(.{ .key = "theme", .value = .{ .string = titan.themes.id_name(id) } });
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const theme = &ctx.options.theme;
        const expected = theme.diff_selection_bg orelse theme.rgba(.selection);
        const row = try box_of(ctx, "diff_line_1");
        // The row box and any box under the numbers; the 2 px sign bar is the accent.
        var fills: u32 = 0;
        for (frame.commands) |command| {
            if (command.kind != .rectangle) continue;
            const box = command.box;
            if (box.x != row.x or box.y != row.y or box.height != row.height) continue;
            if (box.width <= 2) continue;
            try testing.expectEqual(expected, command.kind.rectangle.color);
            fills += 1;
        }
        try testing.expect(fills > 0);
        themes_seen += 1;
    }
    try testing.expect(themes_seen > 2);
}

// reference: src/gui/app_diff_sel.odin:125
test "app Diff pixels: hovering a diff line shows the round + marker on the separator and clicking selects the line" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // Not hovered yet: no + marker.
    try testing.expect(ctx.find_tag("diff_line_plus") == null);

    const row = try box_of(ctx, "diff_line_1");
    const list = try box_of(ctx, "diff_list");
    // Hover over row 1 code area: round + marker appears centred on the gutter separator.
    try t.push(.{ .motion = .{ .position = .{ .x = row.x + 80, .y = row.center().y } } });
    _ = try t.settle(ctx, &app);
    const plus = try box_of(ctx, "diff_line_plus");
    const gutter = app.diff.body.hits[1].text_x - 2 - 8;
    try testing.expectEqual(@as(f32, 14), plus.width);
    try testing.expectEqual(@as(f32, 14), plus.height);
    try testing.expectEqual(list.x + @round(gutter + (2.0 - 14.0) / 2.0), plus.x);
    try testing.expectEqual(list.y + @round(app.diff.body.hits[1].y + (row.height - 14.0) / 2.0), plus.y);

    // Moving onto the + marker marks it hot and clicking selects that line.
    try t.push(.{ .motion = .{ .position = plus.center() } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.body.hovered_plus);
    try t.click(plus.center());
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.body.selection != null);
    try testing.expect(app.diff.body.selection.?.lines);
    try testing.expectEqual(@as(u32, 1), app.diff.body.selection.?.anchor.row);
    try testing.expect(ctx.find_tag("diff_selection_add") != null);

    // Opening the comment box hides the + marker.
    try t.click_tag(ctx, "diff_selection_add");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("diff_line_plus") == null);
}

test "app Diff pixels: the + marker, its bars and the separator share one center" {
    const Edge = struct {
        /// The sum of the two edges as painted: each edge rounds to a physical pixel.
        fn sum(start: f32, length: f32, density: f32) f32 {
            return @round(start * density) + @round((start + length) * density);
        }
    };
    for ([_][2]f32{ .{ 1, 1 }, .{ 1, 2 }, .{ 1.25, 1 }, .{ 1.25, 2 }, .{ 1.5, 1.5 } }) |pair| {
        const zoom, const density = pair;
        errdefer std.debug.print("zoom {d}, density {d}\n", .{ zoom, density });
        var app: App = undefined;
        try frame_app(&app);
        defer app.deinit();
        try with_hunks(&app);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var metrics: Metrics = .pixels(.{ .width = 1400 * zoom, .height = 900 * zoom }, zoom);
        metrics.density = density;
        var t: Testing = .init(gpa, metrics);
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        const row = try box_of(ctx, "diff_line_1");
        const over: titan.event.Point = .{ .x = row.x + 80 * zoom, .y = row.center().y };
        try t.push(.{ .motion = .{ .position = over } });
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const plus = try box_of(ctx, "diff_line_plus");
        const plus_x = Edge.sum(plus.x, plus.width, density);
        const plus_y = Edge.sum(plus.y, plus.height, density);
        var bars: u32 = 0;
        var lines: u32 = 0;
        for (frame.commands) |command| {
            if (command.kind != .rectangle) continue;
            const box = command.box;
            if (box.x <= plus.x or box.x + box.width >= plus.x + plus.width) continue;
            const inside = box.y > plus.y and box.y + box.height < plus.y + plus.height;
            const middle = plus.center().y;
            if (!inside and (box.y > middle or box.y + box.height < middle)) continue;
            try testing.expectEqual(plus_x, Edge.sum(box.x, box.width, density));
            if (inside) {
                try testing.expectEqual(plus_y, Edge.sum(box.y, box.height, density));
                bars += 1;
            } else lines += 1;
        }
        try testing.expectEqual(2, bars);
        try testing.expect(lines > 0);
    }
}

// reference: src/gui/app_diff_text.odin:145-149 (a triple click selects a line's text, not
// a line pick) and :199-203 (Cmd+C copies it without the mark).
test "app Diff pixels: a triple click on code selects the line's text and Cmd+C copies it" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const row = try box_of(ctx, "diff_line_2");
    const at: titan.metrics.Point = .{ .x = row.x + 120, .y = row.center().y };
    for ([_]u8{ 1, 2, 3 }) |clicks| {
        try t.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = at,
            .clicks = clicks,
        } });
        try t.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = at,
            .clicks = clicks,
        } });
    }
    _ = try t.settle(ctx, &app);
    const selection = app.diff.body.selection orelse return error.MissingSelection;
    try testing.expect(!selection.lines);
    try testing.expectEqual(@as(u32, 2), selection.anchor.row);
    try testing.expectEqual(@as(u32, 0), @min(selection.anchor.byte, selection.end.byte));
    try testing.expectEqual(@as(u32, 4), @max(selection.anchor.byte, selection.end.byte));
    try testing.expect(ctx.find_tag("diff_selection_add") == null);
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'c', .mods = .{ .super = true } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("\tnew", t.clipboard_text());
}

// no reference test: user request 2026-12-04 (sideways scroll of the Diff view)
test "app Diff pixels: a sideways wheel scrolls the code of its file and the gutter stays" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const wide: [300]u8 = @splat('n');
    const patch = "@@ -1,2 +1,2 @@\n top\n-old\n+START" ++ wide ++ "\n";
    try app.diff.load_ordered(&.{
        .{ .path = "src/x.lua", .add = 1, .del = 1, .patch = patch },
        .{ .path = "notes.txt", .add = 1, .patch = "--- /dev/null\n@@ -0,0 +1 @@\n+Note\n" },
    }, "feat", "main");
    app.diff.wrap = false;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const text_x = app.diff.body.hits[2].text_x;
    const row = try box_of(ctx, "diff_line_2");
    try t.push(.{ .wheel = .{ .position = row.center(), .delta = .{ .x = 2, .y = 0 } } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.files[0].scroll_x > 0);
    try testing.expectEqual(0, app.diff.files[1].scroll_x);
    try testing.expect(ctx.find_tag("diff_hbar") != null);
    // The gutter keeps its width; the code starts at the same x, cut at the left.
    try testing.expectEqual(text_x, app.diff.body.hits[2].text_x);
    try testing.expect(app.diff.body.hits[2].skip_x > 0);
    try testing.expectEqual(row, try box_of(ctx, "diff_line_2"));
    const record = t.recorded();
    try testing.expect(std.mem.find(u8, record, "\"START") == null);
    // A Shift + wheel goes sideways as well.
    const first = app.diff.files[0].scroll_x;
    try t.push(.{ .wheel = .{
        .position = row.center(),
        .mods = .{ .shift = true },
        .delta = .{ .x = 0, .y = 1 },
    } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.files[0].scroll_x > first);
}

fn thumb_drawn(t: *Testing) bool {
    return std.mem.find(u8, t.recorded(), " tag=hbar_thumb\n") != null;
}

// no reference test: user report 2026-12-04 (the Diff bar hid while the pointer was over it)
test "app Diff pixels: the sideways bar shows over the list and the bar, and fades outside" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const wide: [300]u8 = @splat('n');
    const patch = "@@ -1,2 +1,2 @@\n top\n-old\n+START" ++ wide ++ "\n";
    try app.diff.load_ordered(&.{
        .{ .path = "src/x.lua", .add = 1, .del = 1, .patch = patch },
    }, "feat", "main");
    app.diff.wrap = false;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // (b) The pointer over the code of the scroll area: the bar is drawn.
    try t.move_to(ctx, "diff_line_2");
    _ = try t.settle(ctx, &app);
    try testing.expect(thumb_drawn(&t));
    // (a) The pointer over the bar itself: the bar stays drawn.
    const over_bar = try Testing.center_of(ctx, "diff_hbar");
    try t.push(.{ .motion = .{ .position = over_bar } });
    _ = try t.settle(ctx, &app);
    try testing.expect(thumb_drawn(&t));
    // (c) The pointer outside the list: after the fade the bar is not drawn.
    const away: titan.metrics.Point = .{ .x = 1, .y = 899 };
    try t.push(.{ .motion = .{ .position = away } });
    _ = try t.settle(ctx, &app);
    try testing.expect(!thumb_drawn(&t));
    // (d) A drag of the thumb keeps it drawn while the pointer is away.
    try t.move_to(ctx, "diff_line_2");
    _ = try t.settle(ctx, &app);
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = over_bar } });
    try t.push(.{ .motion = .{ .position = away } });
    _ = try t.settle(ctx, &app);
    try testing.expect(thumb_drawn(&t));
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = away } });
    _ = try t.settle(ctx, &app);
    try testing.expect(!thumb_drawn(&t));
}

// no reference test: user report 2026-12-04 (the Diff bar covered the last row's text)
test "app Diff pixels: the sideways bar does not cover the text of the last row" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const wide: [300]u8 = @splat('n');
    const lines = comptime lines: {
        var text: []const u8 = "";
        for (0..120) |_| text = text ++ " line\n";
        break :lines text;
    };
    const patch = "@@ -1,122 +1,122 @@\n top\n-old\n+START" ++ wide ++ "\n" ++ lines;
    try app.diff.load_ordered(&.{
        .{ .path = "src/x.lua", .add = 1, .del = 1, .patch = patch },
    }, "feat", "main");
    app.diff.wrap = false;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "diff_line_2");
    _ = try t.settle(ctx, &app);
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    const list = try box_of(ctx, "diff_list");
    const bar = try box_of(ctx, "diff_hbar");
    try testing.expect(thumb_drawn(&t));
    // The list is full: a text quad reaches the band's row.
    var last_bottom: f32 = 0;
    // The bottom of each open clip: a row that is cut draws no pixel below it.
    var clips: [32]f32 = undefined;
    var depth: usize = 0;
    for (frame.commands) |*command| {
        const box = command.box;
        switch (command.kind) {
            .scissor_start => {
                try testing.expect(depth < clips.len);
                const outer = if (depth > 0) clips[depth - 1] else std.math.floatMax(f32);
                clips[depth] = @min(outer, box.y + box.height);
                depth += 1;
            },
            .scissor_end => depth -= 1,
            .text => {
                if (!list.contains(box.center())) continue;
                const clip = if (depth > 0) clips[depth - 1] else std.math.floatMax(f32);
                const bottom = @min(box.y + box.height, clip);
                last_bottom = @max(last_bottom, bottom);
                // No text of the list draws in the bar's band.
                try testing.expect(bottom <= bar.y);
            },
            else => {},
        }
    }
    try testing.expect(last_bottom > bar.y - 40);
}

test "app Diff pixels: collapsed rows draw no horizontal bar while a wide opened line draws one" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const wide: [300]u8 = @splat('n');
    const wide_patch = "@@ -1,2 +1,2 @@\n top\n-old\n+START" ++ wide ++ "\n";
    const short_patch = "@@ -1,1 +1,1 @@\n-a\n+b\n";
    try app.diff.load_ordered(&.{
        .{ .path = "a.zig", .add = 1, .del = 1, .patch = wide_patch },
        .{ .path = "b.zig", .add = 1, .del = 1, .patch = short_patch },
        .{ .path = "c.zig", .add = 1, .del = 1, .patch = wide_patch },
        .{ .path = "d.zig", .add = 1, .del = 1, .patch = short_patch },
        .{ .path = "e.zig", .add = 1, .del = 1, .patch = wide_patch },
        .{ .path = "f.zig", .add = 1, .del = 1, .patch = short_patch },
    }, "feat", "main");
    app.diff.wrap = false;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    // Open file 0 and hover its wide line so bar_file activates, then collapse all 6 files.
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "diff_line_2");
    _ = try t.settle(ctx, &app);
    try testing.expect(thumb_drawn(&t));
    for (0..app.diff.count) |i| app.diff.files[i].open = false;
    const list_center = (try box_of(ctx, "diff_list")).center();
    try t.push(.{ .motion = .{ .position = list_center } });
    _ = try t.settle(ctx, &app);
    try testing.expect(!thumb_drawn(&t));
    try testing.expect(ctx.find_tag("diff_hbar") == null);
    // Opening a file with only short lines still draws no horizontal bar.
    app.diff.files[1].open = true;
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "diff_line_3");
    _ = try t.settle(ctx, &app);
    try testing.expect(!thumb_drawn(&t));
    // Opening a file with a wide line draws the horizontal bar.
    app.diff.files[0].open = true;
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "diff_line_2");
    _ = try t.settle(ctx, &app);
    try testing.expect(thumb_drawn(&t));
    try testing.expect(ctx.find_tag("diff_hbar") != null);
}

test "app right pane: wheel over the diff does not move the timeline" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    // Keep a timeline row below the center tabs while the Diff body overflows.
    var t: Testing = .init(gpa, .cells(150, 8));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const list = (try box_of(ctx, "diff_list")).center();
    const before = try box_of(ctx, "diff_toolbar");
    try t.push(.{ .wheel = .{ .position = list, .delta = .{ .x = 0, .y = 3 } } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.body.first > 0);
    try testing.expect(ctx.find_tag("file_0") == null);
    try testing.expect(ctx.find_tag("diff_line_3") != null);
    try testing.expectEqual(null, app.view.cursor);
    try testing.expectEqual(before, try box_of(ctx, "diff_toolbar"));
    const first = app.diff.body.first;
    const center = (try box_of(ctx, "timeline")).center();
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = -10 } } });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(first, app.diff.body.first);
}

test "app right pane: the tab strip, the toolbar and the file rows, in pixels" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    app.toasts.observe_disk(15 << 30);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const card = try box_of(ctx, "right_card");
    // Diff stays at the left. The two strip buttons stay together at the right.
    const strip = try box_of(ctx, "panel_tabs");
    try testing.expectEqual(32, strip.height);
    try testing.expectEqual(card.x, strip.x);
    const tab = try box_of(ctx, "panel_tab");
    const close = try box_of(ctx, "tab_close");
    const plus = try box_of(ctx, "surf_plus");
    const max = try box_of(ctx, "panel_max");
    try testing.expectEqual(30, tab.height);
    try testing.expectEqual(strip.x, tab.x);
    try testing.expectEqual(strip.y + 2, tab.y);
    try testing.expectEqual(max.x, plus.x + plus.width + 3);
    try testing.expectEqual(tab.y, plus.y);
    try testing.expect(close.x > tab.x and close.x + close.width < tab.x + tab.width);
    try testing.expect(plus.x > tab.x + tab.width);
    try testing.expectEqual(titan.IconButton.DEFAULT_SIDE, max.width);
    try testing.expectEqual(titan.IconButton.DEFAULT_SIDE, plus.width);
    try testing.expectEqual(strip.x + strip.width, max.x + max.width);
    // The toolbar: source, head → base, the totals, then the icon buttons in this order on
    // one line.
    const toolbar = try box_of(ctx, "diff_toolbar");
    try testing.expectEqual(34, toolbar.height);
    try testing.expectEqual(toolbar.x + 6, (try box_of(ctx, "source")).x);
    try testing.expectEqual(strip.y + strip.height, toolbar.y);
    const order = [_][]const u8{
        "source",  "head",  "base", "diff_counts", "refresh", "all",
        "stacked", "split", "wrap", "ws",          "tree",
    };
    var last_x: f32 = toolbar.x;
    for (order) |tag| {
        const box = try box_of(ctx, tag);
        try testing.expect(box.x >= last_x);
        try testing.expectApproxEqAbs(toolbar.y + toolbar.height / 2, box.y + box.height / 2, 1);
        last_x = box.x + box.width;
    }
    for ([_][]const u8{ "refresh", "all", "stacked", "split", "wrap", "ws", "tree" }) |tag| {
        const btn = try box_of(ctx, tag);
        try testing.expectEqual(titan.IconButton.DEFAULT_SIDE, btn.width);
        try testing.expectEqual(titan.IconButton.DEFAULT_SIDE, btn.height);
    }
    // The file rows under the toolbar, one per file.
    const first = try box_of(ctx, "file_0");
    try testing.expectEqual(toolbar.y + toolbar.height, first.y);
    try testing.expectEqual(32, first.height);
    try testing.expectEqual(first.y + 32, (try box_of(ctx, "file_1")).y);
    try testing.expect(ctx.find_tag("file_3") != null);
    try testing.expect(ctx.find_tag("file_4") == null);
    // The disk toast at the bottom right of the frame.
    const toast = try box_of(ctx, "toast");
    try testing.expectEqual(380, toast.width);
    try testing.expectEqual(36, toast.height);
    try testing.expectEqual(1400 - 24, toast.x + toast.width);
    try testing.expectEqual(900 - 24, toast.y + toast.height);
    try expect_right_pane_pixels(t.recorded());
}

fn expect_right_pane_pixels(record: []const u8) !void {
    // The reference insets the 380 px card content by 16 px on each side, then cuts off
    // the 20 px close control, two 12 px gaps and the measured 136 px action.
    // That leaves 168 px for the message. Levi stops distributing space within
    // 0.01 px of the target. Check those three coordinates, and no others, with
    // that tolerance: both records paint the same pixels at density 1.
    const message_x = 996 + 16;
    const message_width = 380 - 2 * 16 - 20 - 2 * 12 - 136;
    const action_x = message_x + message_width + 12;
    const close_x = action_x + 136 + 12 + (20 - 16) / 2;
    var expected: []const u8 = @embedFile("../testdata/right_pane_pixels.txt");
    var actual = record;
    const coordinates = [_]struct { golden: []const u8, end: u8, pixel: f32 }{
        .{ .golden = "168x16 z=5", .end = 'x', .pixel = message_width },
        .{ .golden = "1192,850", .end = ',', .pixel = action_x },
        .{ .golden = "1342,850", .end = ',', .pixel = close_x },
    };
    for (coordinates) |coordinate| {
        const prefix = std.mem.find(u8, expected, coordinate.golden) orelse unreachable;
        try testing.expect(actual.len >= prefix);
        try testing.expectEqualStrings(expected[0..prefix], actual[0..prefix]);
        expected = expected[prefix..];
        actual = actual[prefix..];
        const end = std.mem.findScalar(u8, actual, coordinate.end) orelse
            return error.MissingCoordinate;
        const value = try std.fmt.parseFloat(f32, actual[0..end]);
        try testing.expectApproxEqAbs(coordinate.pixel, value, 0.01);
        actual = actual[end..];
        expected = expected[std.mem.findScalar(u8, expected, coordinate.end).?..];
    }
    try testing.expectEqualStrings(expected, actual);
}

test "app right pane: the terminal form at 150 columns" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    try with_hunks(&app);
    app.toasts.push_error("model not found: foo", 0);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(150, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(45, (try box_of(ctx, "right_card")).width);
    try testing.expectEqual(1, (try box_of(ctx, "diff_toolbar")).height);
    try testing.expectEqual(1, (try box_of(ctx, "file_0")).height);
    try expect_golden("right_pane_cells.txt", t.recorded());
}

// reference: src/gui/app_diff.odin:890-906 (the header's copy button copies the path, shows a
// check for COPIED_MS, then the copy icon again)
test "app right pane: a row's buttons copy its path and toggle its section" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "copy_1");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("ui/app/toasts.zig", t.clipboard_text());
    try testing.expectEqual(1, app.diff.copied.?);
    // The section stays open: the copy button took the click.
    try testing.expect(app.diff.files[1].open);
    // The check goes back to the copy icon after a while.
    t.clock_ms += 2000;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(null, app.diff.copied);
    // A click on the row closes its section; the toolbar then still collapses all.
    try t.click_tag(ctx, "file_1");
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.diff.files[1].open);
    try t.click_tag(ctx, "all");
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.diff.any_open());
    try t.click_tag(ctx, "all");
    _ = try t.settle(ctx, &app);
    for (app.diff.files[0..app.diff.count]) |file| try testing.expect(file.open);

    // Open requests the file without changing the diff section's expansion.
    try t.click_tag(ctx, "open_1");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.files[1].open);
    try testing.expectEqual(.diff, app.diff.surface);
    try testing.expect(app.diff.file_shown);
    try testing.expectEqual(.read_path, app.take_intent());
    try testing.expectEqualStrings("ui/app/toasts.zig", app.files.wanted_path().?);
}

test "app right pane: the toolbar toggles, the file tree and the tab's buttons" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.wrap);
    try t.click_tag(ctx, "wrap");
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.diff.wrap);
    try t.click_tag(ctx, "split");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.split);
    try t.click_tag(ctx, "stacked");
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.diff.split);
    try t.click_tag(ctx, "ws");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.diff.whitespace);
    try testing.expect(ctx.find_tag("files_tree") == null);
    try t.click_tag(ctx, "tree");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("files_tree") != null);
    // The expand button: the pane covers the frame and the strip offers the way back.
    try t.click_tag(ctx, "panel_max");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("center_card") == null);
    try testing.expect(ctx.find_tag("sidebar_card") == null);
    try testing.expectEqual(1396, (try box_of(ctx, "right_card")).width);
    try testing.expect(ctx.find_tag("panel_max") == null);
    try t.click_tag(ctx, "panel_restore");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("center_card") != null);
    // Shift+Escape expands it and gives the place back; Escape gives it back.
    try t.press_key(.escape, .{ .shift = true });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.panel_maxed);
    try t.press_key(.escape, .{ .shift = true });
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.panel_maxed);
    try t.press_key(.escape, .{ .shift = true });
    _ = try t.settle(ctx, &app);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.panel_maxed);
    // The tab's ✕ hides the pane, as Cmd+D does.
    try t.click_tag(ctx, "tab_close");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("right_card") == null);
    try testing.expect(app.panels.hidden.get(.right));
}

test "app right pane: open both view menus and show Diff from the center" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "surf_plus");
    _ = try t.settle(ctx, &app);
    const button = try box_of(ctx, "surf_plus");
    const menu = try box_of(ctx, "view_menu");
    try testing.expectEqual(button.x + button.width, menu.x + menu.width);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("view_menu") == null);
    try t.click_tag(ctx, "tab_close");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("right_card") == null);
    try t.click_tag(ctx, "center_plus");
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "view_diff");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("view_menu") == null);
    try testing.expect(ctx.find_tag("right_card") != null);
}

test "view launcher: every row shares the same icon and label x with aligned shortcuts" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    app.terminals.available = true;
    try app.subagents.update(.{ .session = "w_a", .state = "running", .name = "Parser" });
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "surf_plus");
    _ = try t.settle(ctx, &app);
    const menu = try box_of(ctx, "view_menu");
    const frame = try titan.renderer.run_frame(ctx, &t, &app);

    const labels = [_][]const u8{ "Diff", "Files", "Git", "Plan", "Terminal", "/btw" };
    var label_x: [labels.len]?f32 = @splat(null);
    var shortcut_p: ?titan.metrics.Rect = null;
    var shortcut_t: ?titan.metrics.Rect = null;
    var icon_x: ?f32 = null;
    var icon_count: usize = 0;

    var icon_xs: [labels.len]f32 = undefined;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text or cmd.z <= 0) continue;
        if (!menu.contains(cmd.box.center())) continue;
        const data = frame.user_data(cmd);
        if (data != null and data.?.icon != .none) {
            if (icon_count < icon_xs.len) icon_xs[icon_count] = cmd.box.x;
            icon_count += 1;
            continue;
        }
        const text = frame.bytes(cmd.kind.text.text);
        try testing.expect(!std.mem.eql(u8, text, "Parser"));
        for (labels, 0..) |want, i| {
            if (std.mem.eql(u8, text, want)) {
                label_x[i] = cmd.box.x;
            }
        }
        if (std.mem.eql(u8, text, "P")) shortcut_p = cmd.box;
        if (std.mem.eql(u8, text, "T")) shortcut_t = cmd.box;
    }

    const expected_x = label_x[0] orelse return error.MissingDiffLabel;
    for (label_x) |maybe_x| {
        const x = maybe_x orelse return error.MissingLauncherLabel;
        try testing.expectEqual(expected_x, x);
    }
    try testing.expectEqual(labels.len, icon_count);
    icon_x = icon_xs[0];
    for (icon_xs[1..]) |x| try testing.expectEqual(icon_x.?, x);
    const p_box = shortcut_p orelse return error.MissingPlanShortcut;
    const t_box = shortcut_t orelse return error.MissingTerminalShortcut;
    try testing.expect(p_box.x > expected_x);
    try testing.expect(t_box.x > expected_x);
    try testing.expectApproxEqAbs(p_box.x + p_box.width, t_box.x + t_box.width, 1.0);

    // With each terminal slot in use, the Terminal row says why it is dimmed.
    for (1..4) |number| try testing.expect(app.terminals.restore_tab(@intCast(number)) != null);
    const limited = try titan.renderer.run_frame(ctx, &t, &app);
    var limit_color: ?titan.command.Rgba = null;
    for (limited.commands) |*cmd| {
        if (cmd.kind != .text or cmd.z <= 0) continue;
        const text = limited.bytes(cmd.kind.text.text);
        if (std.mem.eql(u8, text, "Terminal (3 of 3 open)")) limit_color = cmd.kind.text.color;
    }
    try testing.expectEqual(ctx.options.theme.rgba(.faint), limit_color.?);
}

test "app right pane: refresh requests the open session diff once" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    app.toasts.observe_disk(15 << 30);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "refresh");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.load_diff, app.take_intent());
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    for ([_][]const u8{ "source", "toast_button" }) |tag| {
        try t.click_tag(ctx, tag);
        _ = try t.settle(ctx, &app);
    }
    try testing.expectEqual(4, app.diff.count);
    try testing.expect(app.diff.any_open());
    try testing.expect(!app.diff.tree);
    try testing.expect(!app.panel_maxed);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expect(ctx.find_tag("diff_list") != null);
}

// reference: src/gui/app_diff.odin:393 (diff_menu: Changes, All session, Uncommitted rows),
// src/gui/app_panel.odin:349 (the source button toggles the menu),
// src/i18n/i18n.odin:1511,1517,1520
test "diff source picker: Changes opens the menu; All recorded edits switches the source" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Uncommitted\"") == null);
    try t.click_tag(ctx, "source");
    _ = try t.settle(ctx, &app);
    for ([_][]const u8{ "source_changes", "source_all", "source_uncommitted" }) |tag| {
        try testing.expect(ctx.find_tag(tag) != null);
    }
    for ([_][]const u8{ "\"Changes\"", "\"All recorded edits\"", "\"Uncommitted\"" }) |label| {
        try testing.expect(std.mem.find(u8, t.recorded(), label) != null);
    }
    try t.click_tag(ctx, "source_all");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("source_all") == null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"All recorded edits\"") != null);
    try testing.expectEqual(app_file.Intent.load_diff, app.take_intent());
}

const ToastScreen = union(enum) {
    app: *App,
    gallery: *titan.gallery.Gallery,

    pub fn run(screen: ToastScreen, ctx: *Context) app_file.Error!void {
        switch (screen) {
            inline else => |view| try view.run(ctx),
        }
    }
};

fn expect_toast_record(
    screen: ToastScreen,
    density: f32,
    close_tag: []const u8,
    page_tag: []const u8,
    message: []const u8,
    margin: f32,
) !void {
    const theme = titan.themes.theme(.catppuccin_mocha);
    const ctx = try Context.create(gpa, .{ .theme = theme, .reduce_motion = true });
    defer ctx.destroy(gpa);
    const logical: Metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    var t: Testing = .init(gpa, logical.with_density(density));
    defer t.deinit();
    _ = try t.settle(ctx, screen);
    const frame = try titan.renderer.run_frame(ctx, &t, screen);
    const page = try box_of(ctx, page_tag);
    const card = try box_of(ctx, "toast");
    const close = try box_of(ctx, close_tag);
    const expected: titan.metrics.Rect = .{
        .x = 1400 - 380 - margin,
        .y = 900 - 36 - margin,
        .width = 380,
        .height = 36,
    };
    try testing.expectEqual(expected, card);
    try testing.expectApproxEqAbs(card.x + card.width - 36, close.x, 0.02);
    try testing.expectEqual(card.y, close.y);
    try testing.expectEqual(20, close.width);
    try testing.expectEqual(card.height, close.height);

    var found_message = false;
    var found_icon = false;
    var found_fill = false;
    var found_border = false;
    for (frame.commands) |item| {
        if (!card.contains(item.box.center())) continue;
        switch (item.kind) {
            .rectangle => |rect| if (std.meta.eql(item.box, card)) {
                try testing.expectEqual(theme.colors.get(.surface), rect.color);
                try testing.expectEqual(8, rect.radius);
                found_fill = true;
            },
            .border => |border| if (std.meta.eql(item.box, card)) {
                try testing.expectEqual(theme.colors.get(.border_focus), border.color);
                found_border = true;
            },
            .text => |label| {
                const value = frame.bytes(label.text);
                if (std.mem.eql(u8, value, message)) {
                    try testing.expectEqual(card.x + 16, item.box.x);
                    try testing.expectEqual(card.center().y, item.box.center().y);
                    try testing.expectEqual(theme.colors.get(.text), label.color);
                    found_message = true;
                } else if (close.contains(item.box.center())) {
                    try testing.expectEqualStrings("×", value);
                    try testing.expectEqual(close.center(), item.box.center());
                    try testing.expectEqual(16, item.box.width);
                    try testing.expectEqual(16, item.box.height);
                    try testing.expectEqual(theme.colors.get(.faint_text), label.color);
                    found_icon = true;
                }
            },
            else => {},
        }
    }
    try testing.expect(found_message and found_icon and found_fill and found_border);
    // The inset is not a button. The top of the button, outside the painted ×, is.
    const hit_area = ctx.hit_area_of(ctx.find_tag(close_tag).?).?;
    try t.click(.{ .x = hit_area.x - 1, .y = close.y + 2 });
    _ = try t.settle(ctx, screen);
    try testing.expect(ctx.find_tag(close_tag) != null);
    try t.click(.{ .x = close.x + 1, .y = close.y + 2 });
    _ = try t.settle(ctx, screen);
    try testing.expect(ctx.find_tag("toast") == null);
    try testing.expectEqual(page, try box_of(ctx, page_tag));
}

test "app toasts: the card keeps text and the dismiss target inside both pixel screens" {
    for ([_]f32{ 1, 2 }) |density| {
        var app: App = undefined;
        try fixed_app(&app);
        defer app.deinit();
        // The record compares with the colors of this theme; the default is Targino.
        app.take_setting(.{ .key = "theme", .value = .{ .string = "catppuccin_mocha" } });
        app.toasts.observe_disk(15 << 30);
        // The room beside the button is 168 px: 21 glyphs of the test font.
        const note = "Only 15.0 GB left on…";
        try expect_toast_record(.{ .app = &app }, density, "toast_x", "center_card", note, 24);
        try testing.expectEqual(0, app.toasts.count);
        var gallery: titan.gallery.Gallery = .{};
        const saved: ToastScreen = .{ .gallery = &gallery };
        try expect_toast_record(saved, density, "toast_close", "save", "Saved", 16);
        try testing.expectEqualSlices(titan.gallery.Action, &.{.toast_close}, gallery.log());
    }
}

test "app toasts: each card casts one shadow and only failures use a danger outline" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    app.toasts.push(.info, "Ready", toasts_file.FOREVER_MS);
    app.toasts.observe_disk(15 << 30);
    app.toasts.push_error("Failed", 0);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const frame = try titan.renderer.run_frame(ctx, &t, &app);
    var shadows: u32 = 0;
    var edges: u32 = 0;
    for (frame.commands, 0..) |item, i| {
        if (item.kind == .custom and item.kind.custom == .popup_shadow) {
            const next = frame.commands[i + 1];
            try testing.expect(next.kind == .rectangle);
            try testing.expectEqual(item.box, next.box);
            try testing.expectEqual(36, next.box.height);
            const shadow = item.kind.custom.popup_shadow;
            try testing.expectEqual(titan.layer.Layer.toast.z(), item.z);
            try testing.expectEqual(titan.command.Rgba{ .a = 64 }, shadow.color);
            try testing.expectEqual(8, shadow.radius);
            try testing.expectEqual(4, shadow.blur);
            try testing.expectEqual(2, shadow.offset_y);
            shadows += 1;
        }
        if (item.kind != .border) continue;
        const data = frame.user_data(&item) orelse continue;
        if (!std.mem.eql(u8, frame.bytes(data.tag), "toast")) continue;
        const color: titan.command.ColorToken = if (edges == 2) .danger else .border_focus;
        try testing.expectEqual(color, data.border_color);
        try testing.expectEqual(ctx.options.theme.rgba(color), item.kind.border.color);
        edges += 1;
    }
    try testing.expectEqual(3, shadows);
    try testing.expectEqual(3, edges);
}

test "app toasts: a repeat extends only the last matching failure" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();
    t.frame_ms = 0;
    app.toasts.push_error("first", 0);
    app.toasts.push_error("second", 0);
    app.toasts.push_error("first", 0);
    try testing.expectEqual(3, app.toasts.count);
    t.clock_ms = toasts_file.ERROR_MS - 1;
    app.toasts.push_error("first", t.clock_ms);
    try testing.expectEqual(3, app.toasts.count);
    const deadline = t.clock_ms + toasts_file.ERROR_MS;
    t.clock_ms = toasts_file.ERROR_MS;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqualStrings("first", app.toasts.items()[0].text());
    try testing.expectEqual(deadline, app.toasts.items()[0].until_ms);
    try testing.expect(ctx.find_tag("toast") != null);
    t.clock_ms = deadline;
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("toast") == null);
}

test "app toasts: a live information notice has only a close button" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    t.frame_ms = 0;
    _ = try t.settle(ctx, &app);
    const regions = [_][]const u8{ "title", "sidebar_card", "center_card", "right_card", "prompt" };
    var before: [regions.len]titan.metrics.Rect = undefined;
    for (regions, &before) |tag, *box| box.* = try box_of(ctx, tag);

    var event: wire.Event = .{
        .session = "s_beta",
        .item = "note",
        .seq = 1,
        .type = .@"item.completed",
        .data = try std.json.parseFromSliceLeaky(wire.Value, scratch,
            \\{"id":"note","kind":"notice","status":"completed",
            \\ "data":{"level":"info","text":"Ready"}}
        , .{}),
    };
    app.toasts.live_ms = t.clock_ms;
    const link = @import("../services/link.zig");
    _ = try link.apply(&app, scratch, .{ .event = event });
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqual(.info, app.toasts.items()[0].kind);
    try testing.expectEqualStrings("Ready", app.toasts.items()[0].text());
    try testing.expect(ctx.find_tag("toast_button") == null);
    try testing.expect(ctx.find_tag("toast_x") != null);
    const toast = try box_of(ctx, "toast");
    try testing.expectEqual(1400 - 24, toast.x + toast.width);
    try testing.expectEqual(900 - 24, toast.y + toast.height);
    for (regions, before) |tag, box| try testing.expectEqual(box, try box_of(ctx, tag));
    t.clock_ms += toasts_file.ERROR_MS;
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("toast") == null);
    event.seq = 2;
    app.toasts.live_ms = t.clock_ms;
    _ = try link.apply(&app, scratch, .{ .event = event });
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "toast_x");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.toasts.count);
    try testing.expectEqualStrings("", t.clipboard_text());
}

test "app toasts: only a fresh live failure of the open session reaches Copy" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    t.frame_ms = 0;
    t.clock_ms = toasts_file.ERROR_MS + 1;
    app.toasts.live_ms = t.clock_ms;
    const link = @import("../services/link.zig");
    var event: wire.Event = .{
        .session = "s_alpha",
        .item = "agent",
        .seq = 1,
        .type = .@"item.completed",
        .data = try std.json.parseFromSliceLeaky(wire.Value, scratch,
            \\{"id":"agent","kind":"agent_message","status":"failed",
            \\ "data":{"text":"partial response","x-ymir/error":"Provider unavailable"}}
        , .{}),
    };
    try testing.expectEqual(.ignored, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(0, app.toasts.count);
    event.session = "s_beta";
    // A toast is for an error that the open chat does not show.
    app.chat_covered = true;
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(1, app.toasts.count);
    const deadline = t.clock_ms + toasts_file.ERROR_MS;
    try testing.expectEqual(deadline, app.toasts.items()[0].until_ms);
    try t.click_tag(ctx, "toast_button");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("Provider unavailable", t.clipboard_text());
    app.toasts.live_ms = t.clock_ms + 100;
    try testing.expectEqual(.ignored, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(deadline, app.toasts.items()[0].until_ms);
    event.seq = 2;
    event.data = try std.json.parseFromSliceLeaky(wire.Value, scratch,
        \\{"id":"agent","kind":"agent_message","status":"completed","data":{"text":"answer"}}
    , .{});
    try testing.expectEqual(.applied, try link.apply(&app, scratch, .{ .event = event }));
    try testing.expectEqual(1, app.toasts.count);
    try testing.expectEqual(deadline, app.toasts.items()[0].until_ms);
}

test "app toasts: hovering at expiry holds the toast until the new deadline" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    t.frame_ms = 0;
    app.toasts.push_error("Held error", 0);
    _ = try t.settle(ctx, &app);
    try t.move_to(ctx, "toast");
    t.clock_ms = toasts_file.ERROR_MS;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(1, app.toasts.count);
    const deadline = toasts_file.ERROR_MS + toasts_file.HOLD_MS;
    try testing.expectEqual(deadline, app.toasts.items()[0].until_ms);
    try t.move_to(ctx, "diff_list");
    t.clock_ms = deadline - 1;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(1, app.toasts.count);
    t.clock_ms = deadline;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.toasts.count);
}

test "app toasts: Copy, then Copied; the ✕ closes; the time runs out" {
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    app.toasts.push_error("model not found: foo", t.clock_ms);
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "toast_button");
    _ = try t.settle(ctx, &app);
    try testing.expectEqualStrings("model not found: foo", t.clipboard_text());
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Copied\"") != null);
    try t.click_tag(ctx, "toast_x");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.toasts.count);
    try testing.expect(ctx.find_tag("toast") == null);
    app.toasts.push_error("second failure", t.clock_ms);
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("toast") != null);
    try t.move_to(ctx, "diff_list");
    t.clock_ms += toasts_file.ERROR_MS;
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.toasts.count);
    try testing.expect(ctx.find_tag("toast") == null);
}

test "K4 clipboard: toast and code block share the clipboard tag and feedback time" {
    const FenceScreen = struct {
        timeline: ymir_client.timeline.Timeline,
        view: timeline_view.View = .{},

        pub fn run(screen: *@This(), ctx: *Context) app_file.Error!void {
            try timeline_view.draw(&screen.view, gpa, &screen.timeline, ctx, .{
                .lines = 20,
                .focused = true,
                .open = true,
                .width = ctx.metrics.size.width,
            });
        }
    };

    // 1. Toast Copy action.
    var app: App = undefined;
    try diff_app(&app);
    defer app.deinit();
    const toast_ctx = try Context.create(gpa, .{});
    defer toast_ctx.destroy(gpa);
    var toast_t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer toast_t.deinit();
    app.toasts.push_error("model not found: foo", toast_t.clock_ms);
    _ = try toast_t.settle(toast_ctx, &app);
    try testing.expect(toast_ctx.find_tag("clipboard") != null);
    try toast_t.click_tag(toast_ctx, "toast_button");
    const toast_clicked_at = toast_t.clock_ms;
    _ = try toast_t.settle(toast_ctx, &app);
    try testing.expectEqualStrings("model not found: foo", toast_t.clipboard_text());
    try testing.expect(std.mem.find(u8, toast_t.recorded(), "\"Copied\"") != null);
    const toast_deadline = toast_ctx.wake_at_ms orelse return error.MissingToastCopyDeadline;
    const toast_feedback_ms = toast_deadline - toast_clicked_at;
    toast_t.clock_ms = toast_deadline;
    _ = try toast_t.settle(toast_ctx, &app);
    try testing.expect(std.mem.find(u8, toast_t.recorded(), "\"Copied\"") == null);
    try testing.expect(std.mem.find(u8, toast_t.recorded(), "\"Copy\"") != null);

    // 2. Code block fence Copy action.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var fence_screen: FenceScreen = .{ .timeline = .init(gpa) };
    defer fence_screen.timeline.deinit();
    defer fence_screen.view.deinit(gpa);
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(),
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"a","kind":"agent_message","status":"completed",
        \\"data":{"text":"```zig\nconst x = 1;\n```\nafter"}}]}
    , .{ .ignore_unknown_fields = true });
    try fence_screen.timeline.load(arena.allocator(), snapshot);
    const fence_ctx = try Context.create(gpa, .{});
    defer fence_ctx.destroy(gpa);
    var fence_t: Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 500 }, 1));
    defer fence_t.deinit();
    _ = try fence_t.settle(fence_ctx, &fence_screen);
    try fence_t.move_to(fence_ctx, "markdown_fence");
    _ = try fence_t.settle(fence_ctx, &fence_screen);
    try testing.expect(fence_ctx.find_tag("clipboard") != null);
    try fence_t.click_tag(fence_ctx, "copy_fence");
    const fence_clicked_at = fence_t.clock_ms;
    _ = try fence_t.settle(fence_ctx, &fence_screen);
    try testing.expectEqualStrings("const x = 1;", fence_t.clipboard_text());
    try testing.expect(std.mem.find(u8, fence_t.recorded(), "\"Copied\"") != null);
    const fence_deadline = fence_ctx.wake_at_ms orelse return error.MissingFenceCopyDeadline;
    const fence_feedback_ms = fence_deadline - fence_clicked_at;
    fence_t.clock_ms = fence_deadline;
    _ = try fence_t.settle(fence_ctx, &fence_screen);
    try testing.expect(std.mem.find(u8, fence_t.recorded(), "\"Copied\"") == null);

    // Both use the same feedback duration.
    try testing.expectEqual(fence_feedback_ms, toast_feedback_ms);
}

test "app Diff vbar: code lines and clip stay clear of the vertical scrollbar" {
    var app: App = undefined;
    try frame_app(&app);
    defer app.deinit();
    const wide: [160]u8 = @splat('w');
    const hunk =
        "@@ -1,18 +1,20 @@\n" ++
        "+DIFF_" ++ wide ++ "\n" ++
        " ctx 2\n ctx 3\n ctx 4\n ctx 5\n ctx 6\n ctx 7\n ctx 8\n ctx 9\n ctx 10\n" ++
        " ctx 11\n ctx 12\n ctx 13\n ctx 14\n ctx 15\n ctx 16\n ctx 17\n ctx 18\n ctx 19\n" ++
        "+DIFF_" ++ wide ++ "\n";
    try app.diff.load_ordered(&.{
        .{ .path = "a.zig", .add = 2, .del = 0, .patch = hunk },
    }, "feat", "main");
    for ([_]bool{ false, true }) |wrap| {
        app.diff.wrap = wrap;
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 360 }, 1));
        defer t.deinit();
        _ = try t.settle(ctx, &app);
        const frame = try titan.renderer.run_frame(ctx, &t, &app);
        const vbar = try box_of(ctx, "diff_vbar");
        const line_box = try box_of(ctx, "diff_line_0");
        try testing.expect(line_box.x + line_box.width <= vbar.x);
        var active_clip: titan.metrics.Rect = .{};
        var saw_code = false;
        for (frame.commands) |cmd| switch (cmd.kind) {
            .scissor_start => active_clip = cmd.box,
            .text => |txt| {
                const shown = frame.bytes(txt.text);
                if (std.mem.startsWith(u8, shown, "DIFF_")) {
                    saw_code = true;
                    const clipped_right = @min(
                        cmd.box.x + cmd.box.width,
                        active_clip.x + active_clip.width,
                    );
                    try testing.expect(clipped_right <= vbar.x);
                }
            },
            else => {},
        };
        try testing.expect(saw_code);
    }
}

test "settings palette: Up/Down wrap, command/setting rank with tie-break, choice closes" {
    const palette_file = @import("../layouts/overlays/palette.zig");
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, cells_wide);
    defer t.deinit();

    // Commands and settings rank by better match first; equal-score tie keeps commands first.
    const commands: wire.CommandsListResult = .{
        .commands = &.{
            .{ .name = "reload_settings" },
            .{ .name = "set_mode" },
        },
    };
    const settings = [_]wire.SettingSchema{
        .{
            .key = "codemode_preferred",
            .type = .boolean,
            .scopes = &.{.session},
            .default = .{ .bool = true },
        },
        .{ .key = "search", .type = .string, .scopes = &.{.session} },
        .{ .key = "theme", .type = .string, .scopes = &.{.global} },
    };
    try app.palette.fill(gpa, commands, .{}, &settings);

    var row_buf: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    // "set_mode" (8 chars, command) and "settings" (8 chars, setting) tie on "set": command first,
    // while both outrank "reload_settings" (word-start match).
    const ranked = app.palette.top_rows("set", &app.status, &row_buf);
    try testing.expectEqual(@as(usize, 3), ranked.len);
    try testing.expectEqualStrings("set_mode", ranked[0].label);
    try testing.expectEqualStrings("settings", ranked[1].label);
    try testing.expectEqualStrings("reload_settings", ranked[2].label);
    try testing.expectEqual(ranked[0].score, ranked[1].score);
    try testing.expect(ranked[1].score > ranked[2].score);

    // Better match wins even when the setting outranks the command ("setti" matches "settings" at
    // prefix and "reload_settings" only at word start).
    const setting_wins = app.palette.top_rows("setti", &app.status, &row_buf);
    try testing.expectEqual(@as(usize, 2), setting_wins.len);
    try testing.expectEqualStrings("settings", setting_wins[0].label);
    try testing.expectEqualStrings("reload_settings", setting_wins[1].label);

    // Open settings palette: Up from 0 wraps to last row; Down from last wraps to 0.
    app.palette.open_settings();
    _ = try t.settle(ctx, &app);
    try testing.expect(app.palette.shown);
    try testing.expectEqual(@as(u32, 0), app.palette.cursor);

    const count = app.palette.rows(&app.status, &row_buf).len;
    try testing.expect(count >= 3);

    try t.press_key(.up, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(u32, @intCast(count - 1)), app.palette.cursor);

    try t.press_key(.down, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(u32, 0), app.palette.cursor);

    // Activating a boolean setting choice closes the palette and emits write_setting.
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.palette.shown);
    try testing.expect(app.take_intent() == .write_setting);
}

test "app settings: images_full_resolution defaults false and syncs to composer and pipeline" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();

    try testing.expect(!app.client_settings.images_full_resolution);
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.composer.images.full_resolution);
    try testing.expect(!app.images.full_resolution);

    app.client_settings.images_full_resolution = true;
    _ = try t.settle(ctx, &app);
    try testing.expect(app.composer.images.full_resolution);
    try testing.expect(app.images.full_resolution);
}
test "app hotkeys: F1/F2/F5 toggle debug overlay, cache, and reload outside terminal focus" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    app.rebuild.set_source("/tmp/src", true);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();

    _ = try t.settle(ctx, &app);
    try testing.expect(!app.debug_overlay);
    try testing.expect(app.debug_stats.cache_enabled);
    try testing.expect(!ctx.cache_bypass);
    try testing.expect(ctx.find_tag("debug_overlay") == null);

    // F1 toggles the debug overlay on and off.
    try t.press_key(.f1, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(app.debug_overlay);
    try testing.expect(ctx.find_tag("debug_overlay") != null);

    // F2 toggles the runtime cache flag in DebugStats and bypasses ymui caches.
    try t.press_key(.f2, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.debug_stats.cache_enabled);
    try testing.expect(ctx.cache_bypass);
    // F5 respects the busy-guard when a session is running, and triggers reload when idle.
    try testing.expect(app.reload_busy());
    try testing.expectEqual(.idle, app.rebuild.step);
    try t.press_key(.f5, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(.idle, app.rebuild.step);

    try app.set_sessions(&.{});
    try testing.expect(!app.reload_busy());
    try t.press_key(.f5, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(.reload_asked, app.rebuild.step);
    app.rebuild.step = .idle;
    // While a terminal tab has focus in the right pane, F1/F2/F5 go to the terminal as ANSI
    // sequences and do not trigger app hotkeys.
    app.terminals.available = true;
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = '`', .mods = .{ .ctrl = true } } });
    _ = try t.settle(ctx, &app);
    const tab = app.terminals.active() orelse return error.NoTerminal;
    const overlay_before = app.debug_overlay;
    const cache_before = app.debug_stats.cache_enabled;
    try t.press_key(.f1, .{});
    try t.press_key(.f2, .{});
    try t.press_key(.f5, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(overlay_before, app.debug_overlay);
    try testing.expectEqual(cache_before, app.debug_stats.cache_enabled);
    try testing.expectEqual(!cache_before, ctx.cache_bypass);
    try testing.expectEqual(.idle, app.rebuild.step);
    try testing.expectEqualStrings("\x1bOP\x1bOQ\x1b[15~", tab.input.items);
}

test "app timeline: live queued count propagates to scroll-to-end pill and tooltip" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena.allocator(),
        snapshot_json,
        .{},
    );
    try app.timeline.load(arena.allocator(), snapshot);
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 320 }, 1));
    defer t.deinit();

    try app.pending.reserve_prompt(gpa, "queued follow-up 1");
    _ = app.pending.push("queued follow-up 1");
    try app.pending.reserve_prompt(gpa, "queued follow-up 2");
    _ = app.pending.push("queued follow-up 2");
    _ = try t.settle(ctx, &app);

    for (0..5) |_| try t.press_key(.up, .{});
    _ = try t.settle(ctx, &app);

    try testing.expectEqual(@as(u32, 2), app.pending.count);
    try testing.expect(ctx.find_tag("scroll_to_end") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Scroll to end · 2 queued") != null);
    try testing.expectEqualStrings(
        "Jump to bottom (2 queued)",
        try toolbar_tip(&t, ctx, &app, "scroll_to_end"),
    );
}

/// Fails when a text or an icon in `card` draws past its right edge. The clip of the list around
/// the card does not count: it is at the card edge only while the card fills the list.
fn expect_ink_inside(result: titan.Frame, card: titan.metrics.Rect) !void {
    var clips: [16]f32 = undefined;
    var depth: usize = 0;
    var seen: u32 = 0;
    for (result.commands) |cmd| {
        switch (cmd.kind) {
            .scissor_start => |axes| {
                const outer = if (depth > 0) clips[depth - 1] else std.math.inf(f32);
                try testing.expect(depth < clips.len);
                const right = cmd.box.x + cmd.box.width;
                const inside = axes.horizontal and cmd.box.y >= card.y;
                clips[depth] = if (inside) @min(outer, right) else outer;
                depth += 1;
            },
            .scissor_end => depth -= 1,
            .text => {
                if (cmd.box.y < card.y or cmd.box.y >= card.y + card.height) continue;
                const edge = if (depth > 0) clips[depth - 1] else std.math.inf(f32);
                const ink = @min(cmd.box.x + cmd.box.width, edge);
                try testing.expect(ink <= card.x + card.width + 0.01);
                seen += 1;
            },
            else => {},
        }
    }
    try testing.expect(seen > 0);
}

test "app timeline: a 300-character output line with wrap off draws no ink past the card edge" {
    const long: [300]u8 = @splat('x');
    const json = "{\"snapshot_seq\":1,\"session\":{\"id\":\"s_beta\",\"status\":\"idle\"," ++
        "\"last_seq\":1},\"items\":[{\"id\":\"i_1\",\"kind\":\"tool_call\"," ++
        "\"status\":\"completed\",\"data\":{\"tool\":\"bash\"," ++
        "\"args\":{\"command\":\"make\"},\"output\":\"" ++ long ++ "\"}}]}";
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, .{
        .ignore_unknown_fields = true,
    });
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 720 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    app.view.toggle_group(0);
    app.view.set_open(0, true);
    _ = try t.settle(ctx, &app);
    const result = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "xxxxxxxx") != null);
    const id = ctx.find_tag("tool_output") orelse return error.MissingCard;
    try expect_ink_inside(result, ctx.box_of(id) orelse return error.MissingCard);
}
