//! File choices through rendered rows and the app's normal composer input path.

const std = @import("std");
const titan = @import("titan");
const app_file = @import("../../../app.zig");
const mention_file = @import("mention.zig");
const gh = @import("../../source_control/github.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Testing = titan.testing.Testing;
const Point = titan.metrics.Point;

// The server can return a superset. The visible row, not the source index, is selected.
const paths = [_][]const u8{
    "other", "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f eight", "f9",
};

const Screen = struct {
    app: app_file.App,
    ctx: *titan.Context,
    renderer: Testing,

    fn init(screen: *Screen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&.{.{ .id = "s", .title = "Files", .status = .idle }});
        try screen.app.set_current("s");
        screen.app.focus = .composer;
        screen.ctx = try titan.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.renderer = .init(gpa, .pixels(.{ .width = 1100, .height = 700 }, 1));
        errdefer screen.renderer.deinit();
        try screen.settle();
        try screen.renderer.write_text("see @f");
        try screen.settle();
        try testing.expectEqual(app_file.Intent.find_files, screen.app.take_intent());
        screen.app.mention.asked = true;
        try screen.app.mention.set_paths(gpa, "f", &paths);
        try screen.settle();
        // Up from the first wraps to the last: the eight visible rows now start at f2.
        try screen.renderer.press_key(.up, .{});
        try screen.settle();
        try testing.expectEqual(9, screen.app.mention.cursor);
    }

    fn deinit(screen: *Screen) void {
        screen.renderer.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.renderer.settle(screen.ctx, &screen.app);
    }

    fn selected(screen: *const Screen) !Point {
        return Testing.center_of(screen.ctx, "mention_selected");
    }

    fn expect_regions(screen: *Screen) !void {
        const frame = screen.renderer.recorded();
        const tags = [_][]const u8{
            "tag=session_0", "tag=main_tab", "tag=prompt_card", "tag=send",
        };
        for (tags) |tag| {
            try testing.expect(std.mem.find(u8, frame, tag) != null);
        }
    }
};

test "app mention pointer: hover keeps the scrolled window still and Enter takes that file" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const last = try screen.selected();
    const pitch = screen.ctx.metrics.line + screen.ctx.metrics.gap(.menu_row_gap);
    const row: Point = .{ .x = last.x, .y = last.y - 6 * pitch };
    try screen.renderer.push(.{ .motion = .{ .position = row } });
    try screen.settle();
    try testing.expectEqual(3, screen.app.mention.cursor);
    try testing.expectEqual(row, try screen.selected());
    try testing.expectEqualStrings("see @f", screen.app.composer.text());
    try screen.expect_regions();
    try screen.renderer.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("see @f3", screen.app.composer.text());
    try testing.expect(!screen.app.mention.visible());
}

test "app mention pointer: a click quotes the scrolled file as one undoable composer edit" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const last = try screen.selected();
    const row: Point = .{ .x = last.x, .y = last.y - screen.ctx.metrics.line };
    // No prior motion. The click must not take the keyboard's selected row.
    try screen.renderer.click(row);
    try screen.settle();
    const edited = "see @\"f eight\"";
    try testing.expectEqualStrings(edited, screen.app.composer.text());
    try testing.expectEqual(edited.len, screen.app.composer.caret);
    try testing.expectEqual(.composer, screen.app.focus);
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try testing.expect(screen.ctx.find_tag("mention_selected") == null);
    try screen.expect_regions();
    try screen.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'z',
        .mods = .{ .ctrl = true },
    } });
    try screen.settle();
    try testing.expectEqualStrings("see @f", screen.app.composer.text());
}

test "app mention pointer: padding and a non-left press do not take a file" {
    var screen: Screen = undefined;
    try screen.init();
    defer screen.deinit();
    const id = screen.ctx.find_tag("mention") orelse return error.TagNotFound;
    const card = screen.ctx.box_of(id) orelse return error.TagNotFound;
    const padding: Point = .{ .x = card.x + 1, .y = card.y + 1 };
    try screen.renderer.push(.{ .motion = .{ .position = padding } });
    try screen.renderer.click(padding);
    const last = try screen.selected();
    try screen.renderer.push(.{ .mouse = .{
        .button = .right,
        .action = .press,
        .position = .{ .x = last.x, .y = last.y - screen.ctx.metrics.line },
    } });
    try screen.settle();
    try testing.expectEqual(last, try screen.selected());
    try testing.expectEqualStrings("see @f", screen.app.composer.text());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
}

const ForgeScreen = struct {
    app: app_file.App,
    ctx: *titan.Context,
    renderer: Testing,

    fn init(screen: *ForgeScreen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&.{.{ .id = "s", .title = "Issues", .status = .idle }});
        try screen.app.set_current("s");
        screen.app.focus = .composer;
        screen.ctx = try titan.Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.renderer = .init(gpa, .pixels(.{ .width = 1100, .height = 700 }, 1));
        errdefer screen.renderer.deinit();

        // Populate PullRequests cache with list rows + detail body, then sync into mention menu.
        screen.app.pulls.project = true;
        screen.app.pulls.source = .keychain;
        var list_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer list_arena.deinit();
        var rows: gh.List = .empty;
        try rows.append(list_arena.allocator(), .{
            .number = 42,
            .title = "Fix scroll bar thumb alignment",
            .state = .open,
            .url = "https://github.com/acme/ship/pull/42",
            .updatedAt = "2026-12-09T12:00:00Z",
            .author = .{ .login = "alice" },
        });
        try rows.append(list_arena.allocator(), .{
            .number = 420,
            .title = "Heading space bar frag L10",
            .state = .open,
            .url = "https://github.com/acme/ship/issues/420",
            .updatedAt = "2026-12-09T10:00:00Z",
            .author = .{ .login = "bob" },
        });
        try rows.append(list_arena.allocator(), .{
            .number = 12,
            .title = "Refine auth retry backoff",
            .state = .open,
            .url = "https://github.com/acme/ship/pull/12",
            .updatedAt = "2026-12-09T11:00:00Z",
            .author = .{ .login = "carol" },
        });
        screen.app.pulls.ask(.{ .list = .{} }, 100, true);
        var work: gh.Work = undefined;
        try testing.expect(screen.app.pulls.take(&work));
        screen.app.pulls.receive(.{
            .arena = list_arena,
            .source = .keychain,
            .payload = .{ .rows = rows },
        }, 100);

        const detail_arena = std.heap.ArenaAllocator.init(gpa);
        screen.app.pulls.ask(.{ .detail = @fromBackingInt(@as(u32, 420)) }, 200, true);
        try testing.expect(screen.app.pulls.take(&work));
        screen.app.pulls.receive(.{
            .arena = detail_arena,
            .source = .keychain,
            .payload = .{ .detail = .{
                .repo = .{ .owner = "acme", .name = "ship" },
                .pull = .{
                    .number = 420,
                    .title = "Heading space bar frag L10",
                    .body = "Investigate vbar_id overflow when scroll bar drags past footer.",
                    .state = .open,
                    .user = .{ .login = "bob" },
                    .html_url = "https://github.com/acme/ship/issues/420",
                },
            } },
        }, 200);

        try screen.app.mention.sync_pull_requests(gpa, &screen.app.pulls);
        try screen.settle();
    }

    fn deinit(screen: *ForgeScreen) void {
        screen.renderer.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *ForgeScreen) !void {
        _ = try screen.renderer.settle(screen.ctx, &screen.app);
    }
};

test "app mention forge: # search mid-prompt inserts ref and records link" {
    var screen: ForgeScreen = undefined;
    try screen.init();
    defer screen.deinit();

    // Mid-prompt trigger `"fix #12"` opens locally without requesting server files.
    try screen.renderer.write_text("fix #12");
    try screen.settle();
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    try testing.expect(screen.app.mention.visible());
    try testing.expect(screen.app.mention.in_forge);
    try testing.expectEqual(@as(u8, 1), screen.app.mention.forge_hit_count);
    try testing.expectEqual(
        @as(u32, 12),
        screen.app.mention.forge.get(screen.app.mention.forge_hits[0].index).number,
    );
    // Highlighted label splits matched digits (`12`) from the title text.
    const recorded_12 = screen.renderer.recorded();
    try testing.expect(std.mem.find(u8, recorded_12, "Refine auth retry backoff") != null);

    // Clear, then test preserving text before AND after `#scroll`: `"check #scroll bug"`.
    screen.app.composer.set_text("");
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.renderer.write_text("check #scroll bug");
    for (0..4) |_| try screen.renderer.press_key(.left, .{}); // caret right after `#scroll`
    try screen.settle();
    try testing.expect(screen.app.mention.visible());
    try testing.expectEqual(
        @as(u32, 42),
        screen.app.mention.forge.get(screen.app.mention.forge_hits[0].index).number,
    );
    try testing.expect(std.mem.find(u8, screen.renderer.recorded(), "#42") != null);
    try testing.expect(std.mem.find(u8, screen.renderer.recorded(), "thumb") != null);

    // Selecting row 0 replaces ONLY `#scroll` with `#42`, keeping `"check "` and `" bug"`.
    try screen.renderer.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings("check #42 bug", screen.app.composer.text());
    try testing.expect(!screen.app.mention.visible());
    try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());

    var linked_buf: [4]mention_file.ForgeSearchItem = undefined;
    const linked = screen.app.mention.active_forge_refs(screen.app.composer.text(), &linked_buf);
    try testing.expectEqual(@as(usize, 1), linked.len);
    try testing.expectEqual(@as(u32, 42), linked[0].number);
    try testing.expectEqual(mention_file.ForgeItemKind.pr, linked[0].kind);

    // Body search `#vbar_id` shows the matching issue with its body snippet excerpt.
    screen.app.composer.set_text("");
    screen.ctx.refresh(@src());
    try screen.settle();
    try screen.renderer.write_text("see #vbar_id");
    try screen.settle();
    try testing.expect(screen.app.mention.visible());
    try testing.expect(std.mem.find(u8, screen.renderer.recorded(), "#420") != null);
    try testing.expect(std.mem.find(u8, screen.renderer.recorded(), "vbar_id") != null);
}

test "app mention forge: negative triggers do not open the # picker in the composer" {
    var screen: ForgeScreen = undefined;
    try screen.init();
    defer screen.deinit();

    const negatives = [_][]const u8{
        "### heading",
        "# space",
        "foo#bar",
        "https://a.com#frag",
        "notes.md#L10",
    };
    for (negatives) |sample| {
        screen.app.composer.set_text(sample);
        screen.ctx.refresh(@src());
        try screen.settle();
        try testing.expect(!screen.app.mention.active);
        try testing.expect(!screen.app.mention.visible());
        try testing.expectEqual(app_file.Intent.none, screen.app.take_intent());
    }
}

test "mention: # trigger activates at start and mid-prompt and skips negatives" {
    const empty_start = mention_file.active_forge_at("#", 1).?;
    try testing.expectEqual(@as(u32, 0), empty_start.trigger.start);
    try testing.expectEqualStrings("", empty_start.query("#"));

    const mid_num = mention_file.active_forge_at("fix #12", 7).?;
    try testing.expectEqual(@as(u32, 4), mid_num.trigger.start);
    try testing.expectEqual(@as(u32, 7), mid_num.trigger.end);
    try testing.expectEqualStrings("12", mid_num.query("fix #12"));

    // Mid-prompt with trailing text preserved.
    const mid_word = mention_file.active_forge_at("check #scroll bug", 13).?;
    try testing.expectEqual(@as(u32, 6), mid_word.trigger.start);
    try testing.expectEqual(@as(u32, 13), mid_word.trigger.end);
    try testing.expectEqualStrings("scroll", mid_word.query("check #scroll bug"));
    // Caret after space closes the trigger.
    try testing.expect(mention_file.active_forge_at("check #scroll bug", 14) == null);
    try testing.expect(mention_file.active_forge_at("check #scroll bug", 17) == null);

    // Multiple references in one prompt.
    const second = mention_file.active_forge_at("compare #45 and #auth", 21).?;
    try testing.expectEqual(@as(u32, 16), second.trigger.start);
    try testing.expectEqualStrings("auth", second.query("compare #45 and #auth"));

    // After newline.
    const after_nl = mention_file.active_forge_at("line one\n#vbar_id", 17).?;
    try testing.expectEqual(@as(u32, 9), after_nl.trigger.start);
    try testing.expectEqualStrings("vbar_id", after_nl.query("line one\n#vbar_id"));

    // Quoted multi-word query.
    const quoted = mention_file.active_forge_at("see #\"scroll bar\"", 16).?;
    try testing.expectEqual(@as(u32, 4), quoted.trigger.start);
    try testing.expectEqual(@as(u32, 17), quoted.trigger.end);
    try testing.expectEqualStrings("scroll bar", quoted.query("see #\"scroll bar\""));

    // Negative cases: must NEVER trigger at any caret offset.
    const negatives = [_][]const u8{
        "### heading",
        "## subheading",
        "# space",
        "fix # space",
        "foo#bar",
        "https://a.com#frag",
        "https://example.com#section",
        "notes.md#L10",
        "file.zig#L10",
        "color:#ff00aa",
        "`#42`",
        "```\n#42\n```",
    };
    for (negatives) |sample| {
        for (0..sample.len + 1) |pos| {
            try testing.expect(mention_file.active_forge_at(sample, @intCast(pos)) == null);
        }
    }
}

test "mention: # Menu ranks items, preserves text on insert, and records refs" {
    var menu: mention_file.Menu = .{};
    defer menu.deinit(gpa);

    const catalog_items = [_]mention_file.ForgeSearchItem{
        .{
            .kind = .issue,
            .number = 91,
            .title = "Heading space bar frag L10",
            .body = "Investigate vbar_id clipping during drag.",
            .state = .open,
            .author = "bob",
            .updated_at = "2026-12-09T09:00:00Z",
        },
        .{
            .kind = .pr,
            .number = 42,
            .title = "Fix scroll bar thumb alignment",
            .body = "Adjusts thumb height calculation.",
            .state = .open,
            .author = "alice",
            .updated_at = "2026-12-09T12:00:00Z",
        },
        .{
            .kind = .pr,
            .number = 420,
            .title = "Refactor scroll container",
            .body = "Cleans up viewport scroll helpers.",
            .state = .merged,
            .author = "carol",
            .updated_at = "2026-12-09T14:00:00Z",
        },
    };
    try menu.set_forge_items(gpa, &catalog_items);

    // Empty `#` opens without asking the server and orders open newest first.
    try testing.expect(!menu.follow("#", 1));
    try testing.expect(!menu.searching());
    try testing.expect(menu.visible());
    var rows_buf: [mention_file.ROWS_MAX]mention_file.Row = undefined;
    const recent = menu.rows(&rows_buf);
    try testing.expectEqual(@as(usize, 3), recent.len);
    const recent0 = menu.forge.get(menu.forge_hits[recent[0].index].index);
    try testing.expectEqual(@as(u32, 42), recent0.number);

    // Exact number `#42` outranks prefix `#420`.
    try testing.expect(!menu.follow("fix #42", 7));
    const num_rows = menu.rows(&rows_buf);
    try testing.expectEqual(@as(usize, 2), num_rows.len);
    const num0 = menu.forge.get(menu.forge_hits[num_rows[0].index].index);
    const num1 = menu.forge.get(menu.forge_hits[num_rows[1].index].index);
    try testing.expectEqual(@as(u32, 42), num0.number);
    try testing.expectEqual(@as(u32, 420), num1.number);

    // Body search `#vbar_id` finds issue #91 with a snippet excerpt.
    try testing.expect(!menu.follow("debug #vbar_id now", 14));
    const body_rows = menu.rows(&rows_buf);
    try testing.expectEqual(@as(usize, 1), body_rows.len);
    const body_hit = &menu.forge_hits[body_rows[0].index];
    try testing.expectEqual(@as(u32, 91), menu.forge.get(body_hit.index).number);
    try testing.expect(std.mem.find(u8, body_hit.snippet(), "vbar_id") != null);

    // Mid-prompt insertion replaces ONLY `#scroll` and preserves surrounding text.
    const prompt = "check #scroll bug";
    try testing.expect(!menu.follow(prompt, 13));
    const scroll_rows = menu.rows(&rows_buf);
    try testing.expect(scroll_rows.len >= 1);
    const edit = menu.edit_of(prompt, 13, scroll_rows[0]).?;
    try testing.expectEqual(@as(u8, 1), edit.count);
    try testing.expectEqual(@as(u32, 6), edit.parts[0].start);
    try testing.expectEqual(@as(u32, 13), edit.parts[0].end);
    try testing.expectEqualStrings("#42", edit.parts[0].text());
    try testing.expectEqual(@as(u32, 9), edit.caret);

    // Selecting via recorded ref list keeps PR #42 linked for chips/submission.
    menu.forge_refs.record(menu.forge.get(menu.forge_hits[scroll_rows[0].index].index));
    const after_text = "check #42 bug";
    var active_refs: [4]mention_file.ForgeSearchItem = undefined;
    const linked = menu.active_forge_refs(after_text, &active_refs);
    try testing.expectEqual(@as(usize, 1), linked.len);
    try testing.expectEqual(@as(u32, 42), linked[0].number);
    try testing.expectEqual(mention_file.ForgeItemKind.pr, linked[0].kind);
    try testing.expectEqualStrings("Fix scroll bar thumb alignment", linked[0].title);

    // Even when a catalog item matches "heading", "space", "bar", "frag", "L10",
    // negative triggers MUST NOT activate or open the picker.
    for ([_][]const u8{
        "### heading",
        "# space",
        "foo#bar",
        "https://a.com#frag",
        "notes.md#L10",
    }) |neg| {
        try testing.expect(!menu.follow(neg, @intCast(neg.len)));
        try testing.expect(!menu.active);
        try testing.expect(!menu.visible());
    }
}
